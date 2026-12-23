// node --test — a Codex thread's earlier turns read back (crow#1874):
// codex-history.mjs pages them from `thread/turns/list` and translates the
// newest that fit, as runtime-history.mjs does Claude's. The recorded case
// is the codex-resume-history golden (codex-runner.test.mjs); this covers
// what a recording can't reach. No Codex, no network.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  CODEX_HISTORY_PARTIAL_TEXT, CODEX_HISTORY_SUMMARY_CODE, HISTORY_PAGE_TURNS, importCodexHistory, readCodexTurns, translateCodexHistory,
} from './codex-history.mjs';
import { codexIds } from './codex-events.mjs';
import { HISTORY_PARTIAL_CODE } from './runtime-history.mjs';
import { SESSION_ID, fakeClock, schemaErrors } from './fixtures/harness.mjs';

const THREAD = '019f3b2a-0000-7000-8000-0000000000aa';
const T0 = 1798000000;
const item = (id) => codexIds.item(THREAD, id);

function assertValid(events) {
  for (const e of events) {
    const errors = schemaErrors(e);
    assert.equal(errors, null, `${e.type} fails schema.json: ${JSON.stringify(errors)}\n${JSON.stringify(e)}`);
  }
}

const user = (id, text, extra = {}) => ({ type: 'userMessage', id, clientId: null, content: [{ type: 'text', text }], ...extra });
const reply = (id, text, at) => ({ type: 'agentMessage', id, text, startedAtMs: at, completedAtMs: at + 100 });
const shell = (id, command, extra = {}) => ({
  type: 'commandExecution', id, command, cwd: '/work/acme', status: 'completed', aggregatedOutput: 'ok\n', exitCode: 0, commandActions: [], ...extra,
});
/** A finished turn `n`: the operator's message, a command and a reply, each at its own time. */
function turn(n, { items, ...extra } = {}) {
  const start = T0 + n * 10;
  return {
    id: `T${n}`, status: 'completed', startedAt: start, completedAt: start + 3, durationMs: 3000, itemsView: 'full',
    items: items || [
      user(`u${n}`, `message ${n}`, { startedAtMs: start * 1000, completedAtMs: start * 1000 }),
      shell(`c${n}`, `/bin/zsh -lc 'cat file${n}'`, { startedAtMs: start * 1000 + 500, completedAtMs: start * 1000 + 1500 }),
      reply(`m${n}`, `reply ${n}`, start * 1000 + 2000),
    ],
    ...extra,
  };
}
const translate = (turns, opts = {}) => translateCodexHistory({ sessionId: SESSION_ID, threadId: THREAD, turns, ...opts });
const ofTurn = (events, n) => events.filter((e) => e.payload.turn_id === codexIds.turn(`T${n}`));

test('each earlier turn imports already finished: its user item, its items, imported on both turn events, at Codex\'s times', () => {
  const { events, turnsShown, turnsTotal, partial } = translate([turn(1), turn(2)]);
  assertValid(events);
  assert.deepEqual([turnsShown, turnsTotal, partial], [2, 2, false]);
  assert.deepEqual(events.map((e) => e.runner_seq), events.map((_, i) => i + 1));
  assert.equal(events.some((e) => e.type === 'session.started'), false, 'the live session announces the thread');
  assert.equal(events.some((e) => e.type === 'notice'), false);
  const first = ofTurn(events, 1);
  assert.deepEqual(first.map((e) => `${e.type} ${e.payload.kind || e.payload.status}`), [
    'item.upserted user_message', 'turn.started completed', 'item.upserted tool_call', 'item.upserted assistant_message', 'turn.completed completed',
  ]);
  const [opener, started, command, answer, done] = first;
  assert.equal(opener.payload.item_id, item('u1'), 'Codex\'s id for a message it has no command id for');
  assert.equal(opener.payload.text, 'message 1');
  assert.equal(started.payload.user_item_id, opener.payload.item_id);
  assert.equal(started.payload.imported, true);
  assert.equal(done.payload.imported, true);
  assert.equal(done.payload.duration_ms, 3000);
  assert.equal(command.payload.tool_kind, 'command');
  assert.equal(command.payload.input.command, 'cat file1');
  assert.equal(answer.payload.text, 'reply 1');
  assert.equal(opener.at, new Date((T0 + 10) * 1000).toISOString());
  assert.equal(command.at, new Date((T0 + 10) * 1000 + 1500).toISOString());
  assert.equal(done.at, new Date((T0 + 13) * 1000).toISOString());
  // Never a time before one already sent.
  const times = events.map((e) => Date.parse(e.at));
  assert.deepEqual(times, [...times].sort((a, b) => a - b));
});

test('a message crowd sent keeps its command id, and one steered into the turn imports as a steer', () => {
  const start = T0 + 10;
  const { events } = translate([turn(1, { items: [
    user('u1', 'run the tests', { clientId: '0c0de000-1874-4000-8000-000000000001', startedAtMs: start * 1000 }),
    shell('c1', 'npm test', { startedAtMs: start * 1000 + 100, completedAtMs: start * 1000 + 900 }),
    user('u2', 'only the router ones', { clientId: '0c0de000-1874-4000-8000-000000000002', startedAtMs: start * 1000 + 500 }),
    reply('m1', 'Done.', start * 1000 + 1000),
  ] })]);
  assertValid(events);
  const users = events.filter((e) => e.payload.kind === 'user_message');
  assert.deepEqual(users.map((e) => [e.payload.item_id, e.payload.delivery]), [
    [item('0c0de000-1874-4000-8000-000000000001'), 'start'],
    [item('0c0de000-1874-4000-8000-000000000002'), 'steer'],
  ]);
  assert.ok(users.every((e) => e.payload.turn_id === codexIds.turn('T1') && e.payload.status === 'completed'));
  assert.equal(events.find((e) => e.type === 'turn.started').payload.user_item_id, users[0].payload.item_id);
});

test('an image the operator sent is listed by type, size and digest, never by its bytes', () => {
  const png = Buffer.from('not really a png');
  const { events } = translate([turn(1, { items: [
    { type: 'userMessage', id: 'u1', content: [{ type: 'text', text: 'what is this?' }, { type: 'image', url: `data:image/png;base64,${png.toString('base64')}` }, { type: 'image', url: 'https://example.test/x.png' }] },
    reply('m1', 'A test.', (T0 + 11) * 1000),
  ] })]);
  assertValid(events);
  const opener = events.find((e) => e.payload.kind === 'user_message');
  assert.equal(opener.payload.images.length, 1, 'only an image Codex holds the bytes of');
  assert.equal(opener.payload.images[0].media_type, 'image/png');
  assert.equal(opener.payload.images[0].byte_length, png.length);
  assert.match(opener.payload.images[0].sha256, /^[0-9a-f]{64}$/);
  assert.equal(JSON.stringify(events).includes(png.toString('base64')), false);
});

test('a failed turn keeps its failure; one still running when its Codex stopped ends interrupted, with its tools', () => {
  const { events } = translate([
    turn(1, {
      status: 'failed', error: { message: 'You exceeded your usage limit', codexErrorInfo: 'usageLimitExceeded' },
      items: [user('u1', 'refactor the router')],
    }),
    turn(2, {
      status: 'inProgress', completedAt: null, durationMs: null,
      items: [user('u2', 'go on'), shell('c2', 'sleep 100', { status: 'inProgress', aggregatedOutput: null, exitCode: null })],
    }),
  ]);
  assertValid(events);
  const failed = ofTurn(events, 1);
  assert.equal(failed.find((e) => e.type === 'turn.started').payload.status, 'failed');
  const done = failed.find((e) => e.type === 'turn.completed').payload;
  assert.equal(done.status, 'failed');
  assert.equal(done.failure.class, 'usage_limit');
  const stopped = ofTurn(events, 2);
  assert.equal(stopped.find((e) => e.type === 'turn.started').payload.status, 'interrupted');
  assert.equal(stopped.find((e) => e.type === 'turn.completed').payload.status, 'interrupted');
  const tool = stopped.filter((e) => e.payload.item_id === item('c2')).at(-1);
  assert.equal(tool.payload.status, 'interrupted', 'no command of an earlier Codex still runs');
});

test('a turn Codex began itself has no user item, and a subagent the history never saw end is ended', () => {
  const { events } = translate([turn(1, { items: [
    user('u1', 'count the TODOs with a helper'),
    { type: 'subAgentActivity', id: 'call_spawn', kind: 'started', agentThreadId: '019f3b2a-0000-7000-8000-0000000000bb', agentPath: '/root/todo_count', model: null, reasoningEffort: null, startedAtMs: (T0 + 11) * 1000, completedAtMs: (T0 + 11) * 1000 },
  ] }), turn(2, { items: [reply('m2', 'The helper found 3.', (T0 + 21) * 1000)] })]);
  assertValid(events);
  const own = ofTurn(events, 2).find((e) => e.type === 'turn.started');
  assert.equal('user_item_id' in own.payload, false);
  const task = events.find((e) => e.payload.tool_kind === 'task');
  assert.ok(task, 'the spawn is a task row');
  const last = events.filter((e) => e.payload.item_id === task.payload.item_id).at(-1);
  assert.notEqual(last.payload.status, 'running');
  const updates = events.filter((e) => e.type === 'task.updated');
  if (updates.length) assert.notEqual(updates.at(-1).payload.status, 'running', 'no task an earlier Codex ran is live');
});

test('the newest turns that fit are kept, and a notice says the older ones are in Codex only', () => {
  const turns = Array.from({ length: 40 }, (_, i) => turn(i + 1));
  // Five events a turn here: room for six turns and the notice.
  const { events, turnsShown, turnsTotal, partial } = translate(turns, { maxEvents: 33 });
  assertValid(events);
  assert.equal(partial, true);
  assert.equal(turnsTotal, 40);
  assert.equal(turnsShown, 6);
  assert.ok(events.length <= 33);
  const [notice] = events;
  assert.equal(notice.type, 'notice');
  assert.deepEqual(notice.payload, {
    level: 'info', code: HISTORY_PARTIAL_CODE, text: CODEX_HISTORY_PARTIAL_TEXT, data: { turns_shown: 6, turns_total: 40 },
  });
  assert.equal(notice.at, events[1].at);
  const shown = [...new Set(events.filter((e) => e.type === 'turn.started').map((e) => e.payload.turn_id))];
  assert.deepEqual(shown, [35, 36, 37, 38, 39, 40].map((n) => codexIds.turn(`T${n}`)));
});

test('the byte cap drops whole turns too', () => {
  const big = 'x'.repeat(60_000);
  const turns = Array.from({ length: 10 }, (_, i) => turn(i + 1, { items: [user(`u${i + 1}`, `message ${i + 1}`), reply(`m${i + 1}`, big, (T0 + (i + 1) * 10) * 1000)] }));
  const { events, turnsShown, partial } = translate(turns, { maxBytes: 200_000 });
  assertValid(events);
  assert.equal(partial, true);
  assert.ok(turnsShown >= 1 && turnsShown < 10);
  assert.ok(events.reduce((n, e) => n + Buffer.byteLength(JSON.stringify(e)), 0) <= 200_000);
  assert.ok(events.some((e) => e.payload.turn_id === codexIds.turn('T10')), 'the newest turn is the one kept');
});

test('one turn over the cap alone keeps its opener and its newest items', () => {
  const start = T0 + 10;
  const items = [user('u1', 'run everything', { startedAtMs: start * 1000 })];
  for (let i = 0; i < 30; i += 1) items.push(shell(`c${i}`, `step ${i}`, { startedAtMs: start * 1000 + i * 10, completedAtMs: start * 1000 + i * 10 + 5 }));
  const { events, turnsShown, partial } = translate([turn(1, { items })], { maxEvents: 12 });
  assertValid(events);
  assert.equal(turnsShown, 1);
  assert.equal(partial, true);
  assert.ok(events.length <= 12);
  assert.equal(events[0].payload.code, HISTORY_PARTIAL_CODE);
  assert.ok(events.some((e) => e.payload.kind === 'user_message'), 'the opener is kept');
  assert.ok(events.some((e) => e.payload.item_id === item('c29')), 'with the newest item');
  assert.equal(events.some((e) => e.payload.item_id === item('c0')), false);
  assert.equal(events.at(-1).type, 'turn.completed');
});

test('when older turns weren\'t read, the notice gives no total', () => {
  const { events, turnsTotal, partial } = translate([turn(7), turn(8)], { older: true });
  assertValid(events);
  assert.equal(partial, true);
  assert.equal(turnsTotal, null);
  assert.deepEqual(events[0].payload.data, { turns_shown: 2 });
});

test('a turn Codex keeps as a summary only says so', () => {
  const { events } = translate([turn(1, { itemsView: 'summary' }), turn(2, { itemsView: 'summary' }), turn(3)]);
  assertValid(events);
  const notice = events.find((e) => e.payload.code === CODEX_HISTORY_SUMMARY_CODE);
  assert.ok(notice);
  assert.equal(notice.payload.level, 'info');
  assert.deepEqual(notice.payload.data, { turns: 2 });
  assert.match(notice.payload.text, /2 earlier turns as a summary only/);
});

test('no turns is no events', () => {
  assert.deepEqual(translate([]), { events: [], turnsShown: 0, turnsTotal: 0, partial: false });
  assert.deepEqual(translate(null), { events: [], turnsShown: 0, turnsTotal: 0, partial: false });
});

// --- Reading the pages ---------------------------------------------------------------

/** A client whose `thread/turns/list` pages `turns` (oldest first) newest first, as Codex does. */
function pagingClient(turns, { fail = () => null, delayMs = 0, clock = null } = {}) {
  const sent = [];
  return {
    sent,
    request(method, params, opts) {
      sent.push([method, params, opts]);
      if (method !== 'thread/turns/list') return Promise.reject(new Error(`no answer for ${method}`));
      const page = sent.length;
      const problem = fail(page);
      if (problem) return Promise.reject(problem);
      if (clock && delayMs) clock.advance(delayMs);
      const newest = [...turns].reverse();
      const from = params.cursor ? Number(params.cursor) : 0;
      const data = newest.slice(from, from + params.limit);
      const next = from + params.limit < newest.length ? String(from + params.limit) : null;
      return Promise.resolve({ data, nextCursor: next, backwardsCursor: data.length ? 'b' : null });
    },
  };
}

test('the turns are paged newest first with every item, and come back oldest first', async () => {
  const turns = Array.from({ length: 7 }, (_, i) => turn(i + 1));
  const client = pagingClient(turns);
  const read = await readCodexTurns({ client, threadId: THREAD, pageTurns: 3 });
  assert.deepEqual(read.turns.map((t) => t.id), turns.map((t) => t.id));
  assert.equal(read.older, false);
  assert.deepEqual(client.sent.map(([m, p]) => [m, p.cursor]), [['thread/turns/list', null], ['thread/turns/list', '3'], ['thread/turns/list', '6']]);
  assert.deepEqual(client.sent[0][1], { threadId: THREAD, cursor: null, limit: 3, sortDirection: 'desc', itemsView: 'full' });
  assert.equal(HISTORY_PAGE_TURNS, 25);
});

test('the read stops once the pages hold more than could be shown', async () => {
  const turns = Array.from({ length: 100 }, (_, i) => turn(i + 1));
  const client = pagingClient(turns);
  const read = await readCodexTurns({ client, threadId: THREAD, pageTurns: 10, maxEvents: 25 });
  assert.equal(client.sent.length, 1, 'ten turns are more than 25 events');
  assert.equal(read.older, true);
  assert.deepEqual(read.turns.map((t) => t.id), turns.slice(90).map((t) => t.id));
});

test('a page after the first that fails, or comes too late, ends the read with the newer turns', async () => {
  const turns = Array.from({ length: 9 }, (_, i) => turn(i + 1));
  const broken = pagingClient(turns, { fail: (page) => (page === 2 ? new Error('Codex app-server retired: exited') : null) });
  const read = await readCodexTurns({ client: broken, threadId: THREAD, pageTurns: 4 });
  assert.equal(read.older, true);
  assert.deepEqual(read.turns.map((t) => t.id), ['T6', 'T7', 'T8', 'T9']);

  const clock = fakeClock(Date.parse('2026-12-22T10:00:00.000Z'));
  const slow = pagingClient(turns, { clock, delayMs: 2500 });
  const late = await readCodexTurns({ client: slow, threadId: THREAD, pageTurns: 4, timeoutMs: 4000, clock });
  assert.equal(late.older, true);
  assert.equal(slow.sent.length, 2, 'the second page took the rest of the time');
  // A request's deadline would retire Codex (codex-app-server.mjs): the read keeps its own.
  assert.deepEqual(slow.sent.map(([, , opts]) => opts), [{ timeoutMs: null, dropOversized: true }, { timeoutMs: null, dropOversized: true }]);
  assert.equal(clock.pendingTimers, 0, 'no timer outlives the read');

  // A first page that never comes fails the read once the time is up.
  const silentClock = fakeClock(Date.parse('2026-12-22T10:00:00.000Z'));
  const silent = { request: () => new Promise(() => {}) };
  const failed = readCodexTurns({ client: silent, threadId: THREAD, timeoutMs: 4000, clock: silentClock });
  silentClock.advance(4000);
  await assert.rejects(failed, /didn't list the thread's turns in 4 s/);

  const none = pagingClient(turns, { fail: () => Object.assign(new Error('thread not loaded: x'), { code: -32600 }) });
  await assert.rejects(readCodexTurns({ client: none, threadId: THREAD }), /thread not loaded/);
  const odd = { request: () => Promise.resolve({ turns: [] }) };
  await assert.rejects(readCodexTurns({ client: odd, threadId: THREAD }), /without its turns/);
});

test('importCodexHistory reads and translates: a thread with no turns imports nothing', async () => {
  const turns = Array.from({ length: 3 }, (_, i) => turn(i + 1));
  const out = await importCodexHistory({ client: pagingClient(turns), sessionId: SESSION_ID, threadId: THREAD });
  assertValid(out.events);
  assert.deepEqual([out.turnsShown, out.turnsTotal, out.partial], [3, 3, false]);
  const empty = await importCodexHistory({ client: pagingClient([]), sessionId: SESSION_ID, threadId: THREAD });
  assert.deepEqual(empty, { events: [], turnsShown: 0, turnsTotal: 0, partial: false });
});
