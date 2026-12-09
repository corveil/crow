// node --test — the detached runner (crow#1618): its query options, journal,
// protocol core, the `claude` process group, and the real runner.mjs over a
// socket. No network, no Claude Code.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { createBridge, PROTOCOL_VERSION } from './bridge.mjs';
import {
  createDescendantTracker, descendantsOf, GROUP_WATCH_SCRIPT, parseProcessTable, spawnClaudeGroup,
} from './claude-process.mjs';
import {
  createRunner, normalizeContent, PERMISSION_MODES, RUNNER_PROTOCOL_VERSION, runnerQueryOptions,
} from './runner-core.mjs';
import { createJournal, JOURNAL_CAP_BYTES, readJournal, streamKey } from './runner-journal.mjs';

// --- Helpers ---------------------------------------------------------------

/** A manual clock: timers fire only when the test advances it. */
function manualClock() {
  let t = 1_000_000;
  let timers = [];
  let nextId = 1;
  const clock = {
    now: () => t,
    setTimer(fn, ms) {
      const id = nextId++;
      timers.push({ id, at: t + Math.max(0, ms || 0), fn });
      return id;
    },
    clearTimer(id) { timers = timers.filter((x) => x.id !== id); },
    async advance(ms) {
      const end = t + ms;
      for (;;) {
        await flush();
        const due = timers.filter((x) => x.at <= end).sort((a, b) => a.at - b.at)[0];
        if (!due) break;
        timers = timers.filter((x) => x !== due);
        t = Math.max(t, due.at);
        due.fn();
      }
      t = end;
      await flush();
    },
  };
  return clock;
}

async function flush() {
  for (let i = 0; i < 20; i++) await new Promise((r) => setImmediate(r));
}

/** A bridge the test speaks for: `emit` is the runner's event callback. */
function fakeBridgeFactory() {
  const made = [];
  const factory = ({ emit, options }) => {
    let endQuery;
    const b = {
      emit, options, commands: [], closed: 0,
      done: null,
      query: {
        modes: [], models: [],
        async setPermissionMode(m) { this.modes.push(m); },
        async setModel(m) { this.models.push(m); },
      },
      handle(cmd) {
        b.commands.push(cmd);
        if (cmd.op === 'message') {
          if (!b.done) b.done = new Promise((r) => { endQuery = r; });
          emit({ kind: 'user', text: cmd.text });
        }
        if (cmd.op === 'respond' && cmd.request_id === 'nope') return 'no pending request nope';
        return null;
      },
      // Closing ends the query, unless the test makes it hang.
      hang: false,
      close() { b.closed++; if (!b.hang) b.end(); },
      /** The query ends (as after close, or when its claude dies). */
      end() {
        if (!b.done) return;
        emit({ kind: 'exit', reason: 'done' });
        endQuery();
        b.done = null;
      },
    };
    made.push(b);
    return b;
  };
  factory.made = made;
  return factory;
}

function fakeConn() {
  const frames = [];
  return {
    frames, closed: false,
    send(f) { frames.push(JSON.parse(JSON.stringify(f))); },
    close() { this.closed = true; },
    of(type) { return frames.filter((f) => f.type === type); },
    result(id) { return frames.find((f) => f.type === 'result' && f.command_id === id); },
    events() { return frames.filter((f) => f.type === 'event'); },
  };
}

function setup(overrides = {}) {
  const clock = manualClock();
  const bridges = fakeBridgeFactory();
  const journal = createJournal({ path: null, capBytes: overrides.capBytes });
  const kills = [];
  const exits = [];
  const cleaned = [];
  const runner = createRunner({
    sessionId: 'S1', runnerId: 'R1', versions: { bundle: 'b1', node: 'v22', sdk: '0.3', claude: '2.1' },
    journal, createBridge: bridges, query: () => {},
    spawnClaude: overrides.spawnClaude || (() => { throw new Error('no claude in this test'); }),
    killGroup: (pid, sig) => { kills.push([pid, sig]); return true; },
    now: clock.now, setTimer: clock.setTimer, clearTimer: clock.clearTimer,
    cleanupFiles: (o) => cleaned.push(o), closeServer: () => {}, exit: (c) => exits.push(c),
    env: { PATH: '/bin', CLAUDECODE: '1' }, pid: 4242,
    ...overrides.deps,
  });
  return { runner, clock, bridges, journal, kills, exits, cleaned };
}

async function connect(runner, ackThrough = 0) {
  const c = fakeConn();
  runner.handleFrame(c, { type: 'hello', protocol: RUNNER_PROTOCOL_VERSION, crowd_version: 't', ack_through: ackThrough });
  await flush();
  return c;
}

async function command(runner, conn, frame) {
  runner.handleFrame(conn, frame);
  await flush();
  return conn.result(frame.command_id);
}

const START = { type: 'start', command_id: 'c-start', options: { cwd: '/w', claude: '/bin/claude', permission_mode: 'plan' } };

// --- Query options -----------------------------------------------------------

test('query options keep Crow hooks on, use the session permission mode and never continue', () => {
  const o = runnerQueryOptions({
    cwd: '/w', claude: '/usr/local/bin/claude', resume: 'conv-1', permissionMode: 'plan',
    env: { PATH: '/bin', CLAUDECODE: '1', CLAUDE_CODE_SESSION_ID: 'x' },
  });
  assert.deepEqual(o.settingSources, ['user', 'project', 'local']);
  assert.equal(o.settings, undefined, 'no disableAllHooks: the runner is the only agent');
  assert.equal(o.permissionMode, 'plan');
  assert.equal(o.resume, 'conv-1');
  assert.equal('continue' in o, false);
  assert.equal(o.pathToClaudeCodeExecutable, '/usr/local/bin/claude');
  assert.equal(o.env.CLAUDECODE, undefined);
  assert.equal(o.env.CLAUDE_CODE_SESSION_ID, undefined);
  assert.equal(o.env.PATH, '/bin');
  assert.equal(runnerQueryOptions({ cwd: '/w', env: {} }).permissionMode, 'default');
  assert.equal(PERMISSION_MODES.includes('bypassPermissions'), false);
});

test('start never passes continue, whatever crowd sends', async () => {
  const { runner, bridges } = setup();
  const c = await connect(runner);
  const r = await command(runner, c, {
    type: 'start', command_id: 'c1', options: { cwd: '/w', claude: '/c', continue: true, resume: 'conv-9' },
  });
  assert.equal(r.ok, true);
  assert.equal('continue' in bridges.made[0].options, false);
  assert.equal(bridges.made[0].options.resume, 'conv-9');
});

test('content blocks: text and images pass; empty or malformed content is refused', () => {
  assert.deepEqual(normalizeContent({ text: 'hi' }), [{ type: 'text', text: 'hi' }]);
  const img = { type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'AA==' } };
  assert.deepEqual(normalizeContent({ content: [img] }), [img]);
  assert.equal(normalizeContent({ content: [] }), null);
  assert.equal(normalizeContent({ content: [{ type: 'text', text: '  ' }] }), null);
  assert.equal(normalizeContent({ content: [{ type: 'video' }] }), null);
  assert.equal(normalizeContent({}), null);
});

test('the bridge takes content blocks and sends them as the user message', async () => {
  const pushed = [];
  const q = ({ prompt }) => {
    const gen = (async function* () { for await (const m of prompt) { pushed.push(m.message.content); return; } })();
    gen.interrupt = async () => {}; gen.close = () => {};
    return gen;
  };
  const events = [];
  const b = createBridge({ query: q, emit: (e) => events.push(e), options: {} });
  const img = { type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'AA==' } };
  assert.equal(b.handle({ op: 'message', content: [{ type: 'text', text: 'look' }, img] }), null);
  await flush();
  assert.deepEqual(pushed[0], [{ type: 'text', text: 'look' }, img]);
  assert.equal(events[0].kind, 'user');
  assert.equal(events[0].text, 'look\n[image]');
});

// --- Journal -------------------------------------------------------------------

test('the journal keeps events until acked and resends what is after the ack', () => {
  const j = createJournal({ path: null });
  for (let i = 1; i <= 4; i++) j.append({ runner_seq: i, event_id: `R:${i}`, event: { kind: 'notice', text: String(i) } });
  assert.equal(j.pending, 4);
  j.ack(2);
  assert.deepEqual(j.after(0).map((e) => e.runner_seq), [3, 4]);
  assert.deepEqual(j.after(3).map((e) => e.runner_seq), [4]);
  j.ack(1); // an old ack changes nothing
  assert.equal(j.pending, 2);
  j.ack(4);
  assert.equal(j.pending, 0);
});

test('only the newest snapshot of a streaming item is kept', () => {
  const j = createJournal({ path: null });
  const up = (seq, item, text) => j.append({ runner_seq: seq, event_id: `R:${seq}`,
    event: { v: 1, type: 'item.upserted', payload: { item_id: item, text } } });
  const delta = (seq, item) => j.append({ runner_seq: seq, event_id: `R:${seq}`,
    event: { v: 1, type: 'item.delta', payload: { item_id: item, text: 'x' } } });
  up(1, 'item:claude:a#0', 'H');
  delta(2, 'item:claude:a#0');
  up(3, 'item:claude:b#0', 'other');
  delta(4, 'item:claude:a#0');
  up(5, 'item:claude:a#0', 'Hello');
  assert.deepEqual(j.after(0).map((e) => e.runner_seq), [3, 5]);
  // The chat vocabulary: an assistant event makes the deltas before it redundant, not other assistants.
  const c = createJournal({ path: null });
  c.append({ runner_seq: 1, event_id: 'R:1', event: { kind: 'assistant', text: 'first' } });
  c.append({ runner_seq: 2, event_id: 'R:2', event: { kind: 'delta', text: 'se' } });
  c.append({ runner_seq: 3, event_id: 'R:3', event: { kind: 'assistant', text: 'second' } });
  assert.deepEqual(c.after(0).map((e) => e.runner_seq), [1, 3]);
  assert.deepEqual(streamKey({ kind: 'notice' }), { tag: null, drops: null });
});

test('the journal reports when unacked events reach the cap', () => {
  assert.equal(JOURNAL_CAP_BYTES, 64 * 1024 * 1024);
  const j = createJournal({ path: null, capBytes: 300 });
  assert.equal(j.append({ runner_seq: 1, event_id: 'R:1', event: { text: 'x'.repeat(100) } }).overCap, false);
  assert.equal(j.append({ runner_seq: 2, event_id: 'R:2', event: { text: 'x'.repeat(200) } }).overCap, true);
  j.ack(2);
  assert.equal(j.append({ runner_seq: 3, event_id: 'R:3', event: { text: 'y' } }).overCap, false);
});

test('the journal file reads back to what was never acked, and compacts', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'crow-journal-'));
  try {
    const file = path.join(dir, 'j');
    const j = createJournal({ path: file });
    j.append({ runner_seq: 1, event_id: 'R:1', event: { kind: 'notice', text: 'one' } });
    j.append({ runner_seq: 2, event_id: 'R:2', event: { kind: 'notice', text: 'two' } });
    j.ack(1);
    j.append({ runner_seq: 3, event_id: 'R:3', event: { kind: 'notice', text: 'three' } });
    assert.equal(fs.statSync(file).mode & 0o777, 0o600);
    let back = readJournal(fs.readFileSync(file, 'utf8') + '{"runner_seq":4,"eve'); // a torn last line
    assert.equal(back.acked, 1);
    assert.deepEqual(back.events.map((e) => e.event_id), ['R:2', 'R:3']);
    j.compact();
    back = readJournal(fs.readFileSync(file, 'utf8'));
    assert.deepEqual(back.events.map((e) => e.event_id), ['R:2', 'R:3']);
    assert.equal(fs.readFileSync(file, 'utf8').split('\n').filter(Boolean).length, 3);
    j.ack(3);
    j.remove();
    assert.equal(fs.existsSync(file), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// --- Protocol --------------------------------------------------------------------

test('hello gets a welcome with the runner\'s identity and state', async () => {
  const { runner } = setup();
  const c = await connect(runner);
  const [w] = c.of('welcome');
  assert.equal(w.runner_id, 'R1');
  assert.equal(w.session_id, 'S1');
  assert.equal(w.protocol, RUNNER_PROTOCOL_VERSION);
  assert.equal(w.pid, 4242);
  assert.deepEqual(w.versions, { events: PROTOCOL_VERSION, bundle: 'b1', node: 'v22', sdk: '0.3', claude: '2.1' });
  assert.equal(w.turn_state, 'not_started');
  assert.equal(w.started, false);
  assert.deepEqual(w.pending_requests, []);
  assert.equal(w.last_seq, 0);
});

test('commands before hello are refused, and a newer connection replaces the old one', async () => {
  const { runner } = setup();
  const stranger = fakeConn();
  runner.handleFrame(stranger, START);
  await flush();
  assert.equal(stranger.result('c-start').ok, false);
  const a = await connect(runner);
  const b = await connect(runner);
  assert.equal(a.closed, true);
  assert.equal((await command(runner, b, START)).ok, true);
  runner.handleFrame(a, { type: 'interrupt', command_id: 'late' });
  await flush();
  assert.equal(a.result('late').ok, false);
});

test('events are numbered, journaled before they are sent, and resent after a reconnect', async () => {
  const { runner, bridges, journal } = setup();
  const a = await connect(runner);
  await command(runner, a, START);
  const bridge = bridges.made[0];
  bridge.emit({ kind: 'ready', sdk_session_id: 'conv-1' });
  bridge.emit({ kind: 'assistant', text: 'hi' });
  bridge.emit({ kind: 'turn_end' });
  const sent = a.events();
  assert.deepEqual(sent.map((e) => e.runner_seq), [1, 2, 3]);
  assert.deepEqual(sent.map((e) => e.event_id), ['R1:1', 'R1:2', 'R1:3']);
  assert.equal(journal.pending, 3);
  runner.handleFrame(a, { type: 'ack', through: 1 });
  assert.equal(journal.pending, 2);

  // crowd goes away; the turn goes on.
  runner.detach(a);
  bridge.emit({ kind: 'notice', text: 'while away' });
  assert.equal(journal.pending, 3);

  // crowd comes back having stored through 2.
  const b = await connect(runner, 2);
  const [w] = b.of('welcome');
  assert.equal(w.sdk_session_id, 'conv-1');
  assert.equal(w.last_seq, 4);
  assert.deepEqual(b.events().map((e) => e.runner_seq), [3, 4]);
  assert.equal(b.frames[0].type, 'welcome');
});

test('runner-made events use the runtime contract envelope', async () => {
  const { runner } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  await command(runner, c, { type: 'force_stop', command_id: 'f' });
  const [e] = c.events();
  assert.equal(e.event.v, PROTOCOL_VERSION);
  assert.equal(e.event.session_id, 'S1');
  assert.equal(e.event.type, 'notice');
  assert.equal(e.event.runner_seq, e.runner_seq);
  assert.equal(e.event.payload.code, 'force_stopped');
  assert.match(e.event.at, /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/);
});

test('a repeated command id is applied once and answered the same', async () => {
  const { runner, bridges } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const msg = { type: 'message', command_id: 'm1', content: [{ type: 'text', text: 'go' }], mode: 'start' };
  assert.equal((await command(runner, c, msg)).ok, true);
  runner.handleFrame(c, msg);
  await flush();
  assert.equal(bridges.made[0].commands.filter((x) => x.op === 'message').length, 1);
  assert.equal(c.frames.filter((f) => f.type === 'result' && f.command_id === 'm1').length, 2);
});

test('message modes: start is refused mid-turn, steer goes in now, queue waits for the turn to end', async () => {
  const { runner, bridges } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const bridge = bridges.made[0];
  await command(runner, c, { type: 'message', command_id: 'm1', text: 'first', mode: 'start' });
  assert.equal(runner.state.turnState, 'running');
  assert.equal((await command(runner, c, { type: 'message', command_id: 'm2', text: 'x', mode: 'start' })).ok, false);
  assert.equal((await command(runner, c, { type: 'message', command_id: 'm3', text: 'steer', mode: 'steer' })).ok, true);
  const queued = await command(runner, c, { type: 'message', command_id: 'm4', text: 'later', mode: 'queue' });
  assert.equal(queued.queued, 1);
  assert.deepEqual(bridge.commands.filter((x) => x.op === 'message').map((x) => x.text), ['first', 'steer']);
  bridge.emit({ kind: 'turn_end' });
  assert.deepEqual(bridge.commands.filter((x) => x.op === 'message').map((x) => x.text), ['first', 'steer', 'later']);
  // The queued message's own events come after the turn end.
  const kinds = c.events().map((e) => e.event.kind);
  assert.ok(kinds.lastIndexOf('turn_end') < kinds.lastIndexOf('user'));
  assert.equal((await command(runner, c, { type: 'message', command_id: 'm5', text: 'x', mode: 'fly' })).ok, false);
});

test('approvals keep waiting while crowd is away and are reported on reconnect', async () => {
  const { runner, bridges } = setup();
  const a = await connect(runner);
  await command(runner, a, START);
  const bridge = bridges.made[0];
  await command(runner, a, { type: 'message', command_id: 'm', text: 'go' });
  runner.detach(a);
  bridge.emit({ kind: 'permission', request_id: 'p-1', tool_name: 'Bash' });
  const b = await connect(runner, 0);
  const [w] = b.of('welcome');
  assert.deepEqual(w.pending_requests, ['p-1']);
  assert.equal(w.turn_state, 'running');
  const r = await command(runner, b, { type: 'respond', command_id: 'r', request_id: 'p-1', behavior: 'allow' });
  assert.equal(r.ok, true);
  assert.equal(bridge.commands.at(-1).op, 'respond');
  bridge.emit({ kind: 'resolved', request_id: 'p-1', behavior: 'allow' });
  assert.deepEqual(runner.state.pending, []);
  assert.equal((await command(runner, b, { type: 'respond', command_id: 'r2', request_id: 'nope', behavior: 'allow' })).ok, false);
});

test('set_options changes the live query and the next one', async () => {
  const { runner, bridges } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const r = await command(runner, c, { type: 'set_options', command_id: 's', options: { permission_mode: 'auto', model: 'opus' } });
  assert.equal(r.ok, true);
  assert.deepEqual(bridges.made[0].query.modes, ['auto']);
  assert.deepEqual(bridges.made[0].query.models, ['opus']);
  assert.equal(runner.queryOptions.permissionMode, 'auto');
  assert.equal((await command(runner, c, { type: 'set_options', command_id: 's2', options: { permission_mode: 'bypassPermissions' } })).ok, false);
});

// --- Interrupt and force stop ---------------------------------------------------

test('an interrupt the turn ignores escalates to closing the query, then reports Claude unresponsive', async () => {
  const { runner, bridges, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const bridge = bridges.made[0];
  bridge.hang = true;
  await command(runner, c, { type: 'message', command_id: 'm', text: 'go' });
  assert.equal((await command(runner, c, { type: 'interrupt', command_id: 'i' })).ok, true);
  assert.equal(bridge.commands.at(-1).op, 'interrupt');
  await clock.advance(9_000);
  assert.equal(bridge.closed, 0);
  await clock.advance(1_500);
  assert.equal(bridge.closed, 1, 'closed after 10 s');
  await clock.advance(5_500);
  const codes = c.events().map((e) => e.event.payload && e.event.payload.code);
  assert.ok(codes.includes('interrupt_unresponsive'));
});

test('an interrupt that ends the turn does not escalate', async () => {
  const { runner, bridges, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const bridge = bridges.made[0];
  await command(runner, c, { type: 'message', command_id: 'm', text: 'go' });
  await command(runner, c, { type: 'interrupt', command_id: 'i' });
  bridge.emit({ kind: 'turn_end', is_error: true });
  await clock.advance(20_000);
  assert.equal(bridge.closed, 0);
  assert.equal(runner.state.turnState, 'idle');
});

test('force stop kills claude\'s group (TERM, then KILL after 3 s) and marks the turn interrupted', async () => {
  const exits = [];
  const children = [];
  const spawnClaude = (opts, hooks) => {
    const child = { pid: 777 };
    children.push({ child, hooks });
    exits.push(hooks.onExit);
    return { child, marker: 'm' };
  };
  const { runner, bridges, clock, kills } = setup({ spawnClaude });
  const c = await connect(runner);
  await command(runner, c, START);
  const bridge = bridges.made[0];
  // The SDK spawns claude through the runner's spawnClaudeCodeProcess.
  bridge.options.spawnClaudeCodeProcess({ command: '/bin/claude', args: [], cwd: '/w', env: {} });
  await command(runner, c, { type: 'message', command_id: 'm', text: 'go' });
  bridge.emit({ kind: 'ready', sdk_session_id: 'conv-1' });
  bridge.emit({ kind: 'permission', request_id: 'p-1' });
  await command(runner, c, { type: 'message', command_id: 'q', text: 'later', mode: 'queue' });

  const r = await command(runner, c, { type: 'force_stop', command_id: 'f' });
  assert.equal(r.ok, true);
  assert.deepEqual(kills, [[777, 'SIGTERM']]);
  assert.equal(runner.state.turnState, 'interrupted');
  assert.equal(runner.state.queued, 0, 'queued messages are dropped');
  await clock.advance(3_000);
  assert.deepEqual(kills, [[777, 'SIGTERM'], [777, 'SIGKILL']]);
  // The query dies with claude; the bridge cancels what was pending.
  bridge.emit({ kind: 'resolved', request_id: 'p-1', behavior: 'cancelled' });
  exits[0](null, 'SIGKILL');
  bridge.end();
  assert.equal(runner.state.turnState, 'interrupted');
  assert.deepEqual(runner.state.pending, []);
  const codes = c.events().map((e) => e.event.payload && e.event.payload.code).filter(Boolean);
  assert.deepEqual(codes, ['force_stopped'], 'a killed claude is not a start failure');
  // The runner stays for the next message, which starts a new turn.
  assert.equal((await command(runner, c, { type: 'message', command_id: 'm2', text: 'again' })).ok, true);
  assert.equal(runner.state.turnState, 'running');
});

test('a message sent after force stop, before the old query ends, waits for it and goes to a new query', async () => {
  const exits = [];
  const spawnClaude = (opts, hooks) => {
    exits.push(hooks.onExit);
    return { child: { pid: 778 }, marker: 'm' };
  };
  const { runner, bridges, clock } = setup({ spawnClaude });
  const c = await connect(runner);
  await command(runner, c, START);
  const bridge = bridges.made[0];
  bridge.options.spawnClaudeCodeProcess({ command: '/bin/claude', args: [], cwd: '/w', env: {} });
  await command(runner, c, { type: 'message', command_id: 'm1', text: 'go' });
  bridge.emit({ kind: 'ready', sdk_session_id: 'conv-1' });
  const dying = bridge.done;

  await command(runner, c, { type: 'force_stop', command_id: 'f' });
  // claude hasn't died yet, so the old query is still running.
  const r = await command(runner, c, { type: 'message', command_id: 'm2', text: 'next' });
  assert.equal(r.ok, true);
  assert.equal(r.queued, 1);
  assert.equal(bridge.commands.filter((x) => x.op === 'message').length, 1, 'not sent into the dying query');
  assert.equal(bridge.done, dying);

  await clock.advance(3_000);
  exits[0](null, 'SIGKILL');
  bridge.end();
  await flush();
  const sent = bridge.commands.filter((x) => x.op === 'message');
  assert.equal(sent.length, 2, 'delivered once the old query ended');
  assert.equal(sent[1].text, 'next');
  assert.notEqual(bridge.done, dying, 'a new query took it');
  assert.equal(runner.state.turnState, 'running');
  assert.equal(runner.state.queued, 0);
});

test('a message sent while an escalated interrupt is closing the query waits for it to end', async () => {
  const { runner, bridges, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const bridge = bridges.made[0];
  bridge.hang = true;
  await command(runner, c, { type: 'message', command_id: 'm1', text: 'go' });
  await command(runner, c, { type: 'interrupt', command_id: 'i' });
  await clock.advance(10_000);
  assert.equal(bridge.closed, 1, 'the interrupt escalated to closing the query');
  const r = await command(runner, c, { type: 'message', command_id: 'm2', text: 'next', mode: 'start' });
  assert.equal(r.ok, true);
  assert.equal(r.queued, 1);
  assert.equal(bridge.commands.filter((x) => x.op === 'message').length, 1);
  bridge.end();
  await flush();
  assert.equal(bridge.commands.filter((x) => x.op === 'message').length, 2);
  assert.equal(runner.state.turnState, 'running');
});

test('claude exiting before the conversation starts is reported as a start failure', async () => {
  let onExit;
  const spawnClaude = (opts, hooks) => {
    onExit = hooks.onExit;
    hooks.onStderr('Error: not logged in\n');
    return { child: { pid: 778 }, marker: 'm' };
  };
  const { runner, bridges } = setup({ spawnClaude });
  const c = await connect(runner);
  await command(runner, c, START);
  bridges.made[0].options.spawnClaudeCodeProcess({ command: '/bin/claude', args: [], cwd: '/w', env: {} });
  onExit(1, null);
  const [e] = c.events();
  assert.equal(e.event.payload.code, 'claude_start_failed');
  assert.match(e.event.payload.text, /status 1/);
  assert.match(e.event.payload.text, /not logged in/);
});

test('the journal cap interrupts the turn and says why', async () => {
  const { runner, bridges } = setup({ capBytes: 2_000 });
  const c = await connect(runner);
  await command(runner, c, START);
  const bridge = bridges.made[0];
  await command(runner, c, { type: 'message', command_id: 'm', text: 'go' });
  runner.detach(c);
  for (let i = 0; i < 20; i++) bridge.emit({ kind: 'tool_result', text: 'x'.repeat(200) });
  assert.equal(bridge.commands.filter((x) => x.op === 'interrupt').length, 1);
  const b = await connect(runner);
  assert.equal(b.events().filter((e) => e.event.payload && e.event.payload.code === 'journal_full').length, 1);
});

// --- Shutdown and orphans -----------------------------------------------------

test('shutdown {when: "idle"} waits for the turn and open requests, then exits once acked', async () => {
  const { runner, bridges, exits, cleaned, journal } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const bridge = bridges.made[0];
  await command(runner, c, { type: 'message', command_id: 'm', text: 'go' });
  bridge.emit({ kind: 'permission', request_id: 'p-1' });
  assert.equal((await command(runner, c, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' })).ok, true);
  await flush();
  assert.equal(runner.state.exitWhenIdle, 'upgrade');
  assert.equal(c.of('welcome').length, 1);
  assert.equal((await command(runner, c, { type: 'message', command_id: 'm2', text: 'x', mode: 'steer' })).ok, false);
  bridge.emit({ kind: 'turn_end' });
  await flush();
  assert.equal(exits.length, 0, 'still waiting on the request');
  bridge.emit({ kind: 'resolved', request_id: 'p-1' });
  await flush();
  assert.equal(runner.state.closing, true);
  // It closed the query and sent session.ended; it waits for crowd's ack.
  assert.equal(bridge.closed, 1);
  const last = c.events().at(-1);
  assert.equal(last.event.type, 'session.ended');
  assert.equal(last.event.payload.reason, 'stopped');
  assert.equal(exits.length, 0);
  runner.handleFrame(c, { type: 'ack', through: last.runner_seq });
  await flush();
  assert.deepEqual(exits, [0]);
  assert.deepEqual(cleaned, [{ keepJournal: false }]);
  assert.equal(journal.pending, 0);
});

test('a shutdown crowd never acks keeps the journal and record for crowd to read', async () => {
  const { runner, bridges, exits, cleaned, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  bridges.made[0].emit({ kind: 'notice', text: 'unacked' });
  runner.handleFrame(c, { type: 'shutdown', reason: 'stopped', when: 'now' });
  await clock.advance(10);
  await clock.advance(6_000);
  assert.deepEqual(exits, [0]);
  assert.deepEqual(cleaned, [{ keepJournal: true }]);
});

/** A started runner with a working `claude` whose query won't end on close,
 *  which ignores SIGTERM, and whose events crowd never acks. */
async function stuckShutdownSetup() {
  const exitsOfClaude = [];
  const spawnClaude = (opts, hooks) => {
    exitsOfClaude.push(hooks.onExit);
    return { child: { pid: 900 }, marker: 'm' };
  };
  const env = setup({ spawnClaude });
  const c = await connect(env.runner);
  await command(env.runner, c, START);
  const bridge = env.bridges.made[0];
  bridge.hang = true;
  bridge.options.spawnClaudeCodeProcess({ command: '/bin/claude', args: [], cwd: '/w', env: {} });
  await command(env.runner, c, { type: 'message', command_id: 'm', text: 'go' });
  return { ...env, c, bridge };
}

test('a shutdown that waits out every step still ends inside crowd\'s 8 s stop window', async () => {
  const { runner, c, exits, kills, cleaned, clock } = await stuckShutdownSetup();
  runner.handleFrame(c, { type: 'shutdown', reason: 'stopped', when: 'now' });
  // 5 s for the query, 1 s after SIGTERM to claude, 1 s for the last acks.
  await clock.advance(6_990);
  assert.equal(exits.length, 0);
  assert.deepEqual(kills, [[900, 'SIGTERM'], [900, 'SIGKILL']]);
  await clock.advance(20);
  assert.deepEqual(exits, [0]);
  assert.deepEqual(cleaned, [{ keepJournal: true }], 'unacked events stay for crowd');
});

test('SIGTERM during a shutdown cuts it short: claude gets SIGKILL and the runner exits', async () => {
  const { runner, c, exits, kills, cleaned, clock } = await stuckShutdownSetup();
  runner.handleFrame(c, { type: 'shutdown', reason: 'stopped', when: 'now' });
  await clock.advance(100);
  assert.equal(exits.length, 0, 'still waiting for the query');
  runner.terminate();
  await flush();
  assert.deepEqual(exits, [0]);
  assert.deepEqual(kills, [[900, 'SIGTERM'], [900, 'SIGKILL']]);
  assert.deepEqual(cleaned, [{ keepJournal: true }]);
  assert.equal(c.events().at(-1).event.type, 'session.ended');
});

test('SIGTERM with no shutdown running starts one', async () => {
  const { runner, exits, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  runner.terminate();
  await flush();
  assert.equal(runner.state.closing, true);
  const last = c.events().at(-1);
  assert.equal(last.event.type, 'session.ended');
  runner.handleFrame(c, { type: 'ack', through: last.runner_seq });
  await clock.advance(10);
  assert.deepEqual(exits, [0]);
});

test('with no crowd for 24 hours and nothing running, the runner exits', async () => {
  const { runner, bridges, exits, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  await command(runner, c, { type: 'message', command_id: 'm', text: 'go' });
  runner.detach(c);
  await clock.advance(25 * 3600 * 1000);
  assert.equal(exits.length, 0, 'a running turn keeps it');
  // Idle now, and away for over 24 h: it goes at the next check.
  bridges.made[0].emit({ kind: 'turn_end' });
  await clock.advance(11 * 60 * 1000);
  assert.deepEqual(exits, [0]);
});

test('a runner idle for under 24 hours without crowd stays', async () => {
  const { runner, exits, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  runner.detach(c);
  await clock.advance(23 * 3600 * 1000);
  assert.equal(exits.length, 0);
  // crowd looks in, then leaves again: the clock starts over.
  const b = await connect(runner);
  runner.detach(b);
  await clock.advance(23 * 3600 * 1000);
  assert.equal(exits.length, 0);
  await clock.advance(1 * 3600 * 1000 + 11 * 60 * 1000);
  assert.deepEqual(exits, [0]);
});

// --- claude's process group ------------------------------------------------------

test('ps rows parse, and descendants are found through the tree', () => {
  const rows = parseProcessTable([
    '  100     1   100 Tue Dec  8 19:20:01 2026',
    '  200   100   200 Tue Dec  8 19:20:02 2026',
    '  300   200   200 Tue Dec  8 19:20:03 2026',
    '  400     1   400 Tue Dec  8 19:20:04 2026',
    'garbage',
  ].join('\n'));
  assert.equal(rows.length, 4);
  assert.equal(rows[0].start, Math.floor(Date.UTC(2026, 11, 8, 19, 20, 1) / 1000));
  assert.deepEqual(descendantsOf(rows, [100]).map((r) => r.pid).sort(), [200, 300]);
});

test('the tracker kills what claude left, but not a reused pid', async () => {
  const start = 1_800_000_000;
  let table = [
    { pid: 50, ppid: 1, pgid: 50, start: start - 10 },  // the runner
    { pid: 60, ppid: 50, pgid: 60, start },              // claude
    { pid: 61, ppid: 60, pgid: 60, start: start + 1 },   // an MCP server
    { pid: 62, ppid: 61, pgid: 62, start: start + 2 },   // a setsid daemon
  ];
  const killed = [];
  const tracker = createDescendantTracker(60, 'mk', {
    readTable: async () => table, readMarked: async (pids) => pids.filter((p) => p === 70),
    kill: (row) => killed.push(row.pid), selfPid: 50,
  });
  await tracker.poll();
  // claude exits; 62 survives (reparented), 61 died and its pid was reused; 70 slipped out between polls.
  table = [
    { pid: 50, ppid: 1, pgid: 50, start: start - 10 },
    { pid: 61, ppid: 1, pgid: 61, start: start + 99 },
    { pid: 62, ppid: 1, pgid: 62, start: start + 2 },
    { pid: 70, ppid: 1, pgid: 70, start: start + 5 },
    { pid: 80, ppid: 1, pgid: 80, start: start - 100 },
  ];
  const pids = await tracker.cleanup();
  assert.deepEqual(pids.sort(), [62, 70]);
  assert.deepEqual(killed.sort(), [62, 70]);
});

test('the watcher script holds fd 3 and execs the command without it', () => {
  assert.match(GROUP_WATCH_SCRIPT, /read -r _ <&3; kill -TERM 0; sleep 5; kill -KILL 0/);
  assert.match(GROUP_WATCH_SCRIPT, /exec "\$@" 3<&-/);
});

function alive(pid) {
  try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; }
}

async function until(pred, ms = 8000) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (pred()) return true;
    await new Promise((r) => setTimeout(r, 50));
  }
  return pred();
}

test('claude never outlives its runner: the group is ended when the runner dies', { timeout: 20000 }, async () => {
  // A stand-in runner: starts `sleep` through spawnClaudeGroup, prints its pid, then dies.
  const helper = `
    import { spawnClaudeGroup } from ${JSON.stringify(new URL('./claude-process.mjs', import.meta.url).href)};
    const { child } = spawnClaudeGroup({ command: '/bin/sleep', args: ['60'], cwd: '/', env: process.env });
    child.on('spawn', () => { process.stdout.write(child.pid + '\\n'); setTimeout(() => process.kill(process.pid, 'SIGKILL'), 300); });
  `;
  const runner = spawn(process.execPath, ['--input-type=module', '-e', helper], { stdio: ['ignore', 'pipe', 'inherit'] });
  let out = '';
  runner.stdout.on('data', (d) => { out += d; });
  await new Promise((r) => runner.on('exit', r));
  const pid = Number(out.trim());
  assert.ok(pid > 1, 'the helper printed the CLI pid');
  // The watcher saw EOF on fd 3 and sent the group SIGTERM.
  assert.equal(await until(() => !alive(pid)), true, `pid ${pid} outlived its runner`);
});

test('claude\'s exit takes the rest of its group with it', { timeout: 20000 }, async () => {
  const sh = '/bin/sleep 60 & echo $!; exit 0';
  let out = '';
  await new Promise((resolve) => {
    const { child } = spawnClaudeGroup({ command: '/bin/sh', args: ['-c', sh], cwd: '/', env: process.env }, {
      onExit: resolve,
    });
    child.stdout.on('data', (d) => { out += d; });
  });
  const pid = Number(out.trim());
  assert.ok(pid > 1);
  assert.equal(await until(() => !alive(pid)), true, `pid ${pid} outlived claude`);
});

// --- The real runner.mjs over its socket -----------------------------------------

test('runner.mjs serves the socket, then stops and removes its files', { timeout: 20000 }, async () => {
  // Short: sun_path is 104 bytes on macOS.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'crt-'));
  const sock = path.join(dir, 's.sock');
  const rec = path.join(dir, 's.json');
  fs.writeFileSync(rec, JSON.stringify({ session_id: 's', runner_id: 'run-1', bundle_version: 'b', claude_version: '2.1' }));
  const child = spawn(process.execPath, [new URL('./runner.mjs', import.meta.url).pathname,
    '--session', 's', '--socket', sock, '--record', rec], { stdio: ['ignore', 'ignore', 'pipe'] });
  let stderr = '';
  child.stderr.on('data', (d) => { stderr += d; });
  const exited = new Promise((r) => child.on('exit', (code) => r(code)));
  try {
    assert.equal(await until(() => fs.existsSync(sock)), true, 'socket appeared: ' + stderr);
    assert.equal(fs.statSync(sock).mode & 0o777, 0o600);
    const s = net.connect(sock);
    s.setEncoding('utf8');
    const lines = [];
    let buf = '';
    s.on('data', (d) => {
      buf += d;
      let i;
      while ((i = buf.indexOf('\n')) >= 0) { lines.push(JSON.parse(buf.slice(0, i))); buf = buf.slice(i + 1); }
    });
    s.write(JSON.stringify({ type: 'hello', protocol: RUNNER_PROTOCOL_VERSION, crowd_version: 't', ack_through: 0 }) + '\n');
    assert.equal(await until(() => lines.length >= 1), true);
    assert.equal(lines[0].type, 'welcome');
    assert.equal(lines[0].runner_id, 'run-1');
    assert.equal(lines[0].pid, child.pid);
    s.write(JSON.stringify({ type: 'shutdown', command_id: 'x', reason: 'stopped', when: 'now' }) + '\n');
    assert.equal(await until(() => lines.some((l) => l.type === 'event')), true);
    const ended = lines.find((l) => l.type === 'event');
    assert.equal(ended.event.type, 'session.ended');
    s.write(JSON.stringify({ type: 'ack', through: ended.runner_seq }) + '\n');
    assert.equal(await exited, 0);
    assert.equal(fs.existsSync(sock), false);
    assert.equal(fs.existsSync(rec), false);
    assert.equal(fs.existsSync(path.join(dir, 's.journal')), false);
    assert.match(fs.readFileSync(path.join(dir, 's.log'), 'utf8'), /listening/);
  } finally {
    child.kill('SIGKILL');
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('runner.mjs --check says hello and exits', async () => {
  const child = spawn(process.execPath, [new URL('./runner.mjs', import.meta.url).pathname, '--check'],
    { stdio: ['ignore', 'pipe', 'inherit'] });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  const code = await new Promise((r) => child.on('exit', r));
  assert.equal(code, 0);
  const hello = JSON.parse(out.split('\n')[0]);
  assert.equal(hello.type, 'hello');
  assert.equal(hello.role, 'runner');
  assert.equal(hello.protocol, PROTOCOL_VERSION);
  assert.equal(hello.runner_protocol, RUNNER_PROTOCOL_VERSION);
});
