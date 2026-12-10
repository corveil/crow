// node --test — a conversation's earlier turns, read back from Claude Code's
// transcript (crow#1686): finding the transcript, walking its chain across
// compactions, turning it into the contract's events, and the bounds. Every
// transcript here is a fixture or built in the test, and every file system a
// fake: never the operator's ~/.claude (ADR 0012).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readdirSync, readFileSync } from 'node:fs';
import { wireBytes } from './runtime-events.mjs';
import {
  HISTORY_MAX_BYTES, HISTORY_MAX_EVENTS, HISTORY_PARTIAL_CODE, HISTORY_PARTIAL_TEXT, TRANSCRIPT_FORMAT_CODE,
  claudeConfigDir, findTranscript, groupTurns, importHistory, projectDirName, readChain, translateHistory,
} from './runtime-history.mjs';
import { CONV, SESSION_ID, TRANSCRIPT_FIXTURES, readContractFixture, schemaErrors } from './fixtures/harness.mjs';

function assertValid(events) {
  for (const e of events) {
    const errors = schemaErrors(e);
    assert.equal(errors, null, `${e.type} fails schema.json: ${JSON.stringify(errors)}\n${JSON.stringify(e)}`);
  }
}

const fixture = (name) => readFileSync(new URL(name, TRANSCRIPT_FIXTURES), 'utf8');

function translate(text, opts = {}) {
  return translateHistory({ sessionId: SESSION_ID, text, turns: groupTurns(readChain(text)), ...opts });
}

const upserts = (events) => events.filter((e) => e.type === 'item.upserted').map((e) => e.payload);
/** Each item as its last upsert left it. */
function finalItems(events) {
  const byId = new Map();
  for (const p of upserts(events)) byId.set(p.item_id, p);
  return [...byId.values()];
}
const ofType = (events, type) => events.filter((e) => e.type === type);

/**
 * A transcript built record by record, as Claude Code writes one: each record
 * a child of the one before unless the test says otherwise.
 */
function transcript() {
  const recs = [];
  let last = null;
  let n = 0;
  let t = Date.parse('2026-12-08T10:00:00.000Z');
  const add = (fields, { parent = last, chain = true } = {}) => {
    n += 1;
    t += 1000;
    const r = {
      parentUuid: parent, isSidechain: false, userType: 'external', cwd: '/w', sessionId: CONV, version: '2.1.340',
      uuid: `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`, timestamp: new Date(t).toISOString(), ...fields,
    };
    recs.push(r);
    if (chain) last = r.uuid;
    return r;
  };
  return {
    recs,
    add,
    get last() { return last; },
    set last(v) { last = v; },
    prompt(content, extra = {}, opts) {
      return add({ type: 'user', message: { role: 'user', content }, promptSource: 'typed', origin: { kind: 'human' }, ...extra }, opts);
    },
    say(messageId, blocks, usage = { input_tokens: 10, output_tokens: 5 }) {
      return blocks.map((b) => add({
        type: 'assistant', requestId: `req_${messageId}`,
        message: { id: messageId, type: 'message', role: 'assistant', model: 'claude-opus-5-5', content: [b], usage },
      }));
    },
    result(toolUseId, content, extra = {}, opts) {
      const block = { type: 'tool_result', tool_use_id: toolUseId, content };
      if (extra.isError) block.is_error = true;
      const fields = { type: 'user', message: { role: 'user', content: [block] } };
      if (extra.toolUseResult !== undefined) fields.toolUseResult = extra.toolUseResult;
      if (extra.toolDenialKind) fields.toolDenialKind = extra.toolDenialKind;
      return add(fields, opts);
    },
    system(subtype, fields = {}, opts) { return add({ type: 'system', subtype, ...fields }, opts); },
    queued(attachment) { return add({ type: 'attachment', attachment: { type: 'queued_command', ...attachment } }); },
    text() { return recs.map((r) => JSON.stringify(r)).join('\n') + '\n'; },
  };
}

const bash = (id, command = 'ls') => ({ type: 'tool_use', id, name: 'Bash', input: { command } });
const text = (s) => ({ type: 'text', text: s });

/** `turns` turns of one prompt and one reply each: four events a turn. */
function manyTurns(turns, reply = (i) => `reply ${i}`) {
  const tr = transcript();
  for (let i = 0; i < turns; i++) {
    tr.prompt(`prompt ${i}`);
    tr.say(`msg_${i}`, [text(reply(i))]);
  }
  return tr;
}

// --- The golden scenario ---

test('the fixture transcript gives the golden imported-history events', () => {
  const out = translate(fixture('imported-history.jsonl'));
  assertValid(out.events);
  assert.deepEqual(out.events, readContractFixture('imported-history.json'));
  assert.deepEqual([out.turnsShown, out.turnsTotal, out.partial], [2, 2, false]);
});

test('every transcript fixture has its golden scenario', () => {
  for (const f of readdirSync(TRANSCRIPT_FIXTURES).filter((n) => n.endsWith('.jsonl'))) {
    assert.ok(readContractFixture(f.replace(/\.jsonl$/, '.json')).length, f);
  }
});

test('read-back turns are finished: final statuses, folded as the view folds any, nothing open', () => {
  const { events } = translate(fixture('imported-history.jsonl'));
  for (const e of [...ofType(events, 'turn.started'), ...ofType(events, 'turn.completed')]) {
    assert.equal(e.payload.status, 'completed');
    assert.equal(e.payload.imported, true);
  }
  for (const item of finalItems(events)) {
    assert.ok(['completed', 'failed', 'cancelled', 'interrupted'].includes(item.status), `${item.item_id} is ${item.status}`);
  }
  assert.deepEqual(events.filter((e) => e.type.startsWith('request.') || e.type === 'session.started'), []);
  // Each turn's events sit between its turn.started and its turn.completed.
  let open = null;
  for (const e of events) {
    if (e.type === 'turn.started') { assert.equal(open, null); open = e.payload.turn_id; }
    else if (e.type === 'turn.completed') { assert.equal(e.payload.turn_id, open); open = null; }
    else if (e.type === 'item.upserted' && e.payload.kind !== 'user_message') assert.equal(e.payload.turn_id, open);
  }
  // Every `at` is the record's own time, never going back.
  assert.equal(events[0].at, '2026-12-08T17:21:42.000Z');
  assert.ok(events.every((e, i) => i === 0 || e.at >= events[i - 1].at));
});

test('the ids are the live ones, so a second import is the same events', () => {
  const text = fixture('imported-history.jsonl');
  const { events } = translate(text);
  assert.deepEqual(translate(text).events, events);
  const ids = new Set(finalItems(events).map((i) => i.item_id));
  for (const id of ['item:claude:0f1e2d3c-0001-4a5b-8c6d-7e8f9a0b1c2d', 'item:claude:msg_01HistA#0',
    'item:claude:toolu_01HistBash1', 'item:claude:toolu_01HistTask1', 'item:claude:msg_04HistD#0']) {
    assert.ok(ids.has(id), id);
  }
  assert.deepEqual(ofType(events, 'turn.started').map((e) => e.payload.turn_id),
    ['turn:claude:0f1e2d3c-0001-4a5b-8c6d-7e8f9a0b1c2d', 'turn:claude:0f1e2d3c-0009-4a5b-8c6d-7e8f9a0b1c2d']);
});

test('the result of a parallel call, off the parent chain, still finishes its call', () => {
  const { events } = translate(fixture('imported-history.jsonl'));
  const edit = finalItems(events).find((i) => i.item_id === 'item:claude:toolu_01HistEdit1');
  assert.equal(edit.status, 'completed');
  assert.equal(edit.result.type, 'file_change');
  // The subagent's own sidechain record isn't a prompt.
  assert.equal(upserts(events).filter((i) => i.kind === 'user_message').length, 2);
});

// --- The chain ---

test('the chain runs back across a compaction to the turns before it', () => {
  const tr = transcript();
  tr.prompt('before the compaction');
  tr.say('msg_a', [text('first answer')]);
  const before = tr.last;
  tr.system('compact_boundary', {
    logicalParentUuid: before, content: 'Conversation compacted',
    compactMetadata: { trigger: 'auto', preTokens: 180000, postTokens: 9000 },
  }, { parent: null });
  tr.prompt('This session is being continued from a previous conversation…', { isCompactSummary: true, isVisibleInTranscriptOnly: true });
  tr.prompt('after the compaction');
  tr.say('msg_b', [text('second answer')]);
  const { events } = translate(tr.text());
  assertValid(events);
  assert.deepEqual(upserts(events).filter((i) => i.kind === 'user_message').map((i) => i.text),
    ['before the compaction', 'after the compaction']);
  const [compacted] = ofType(events, 'notice');
  assert.equal(compacted.payload.code, 'compacted');
  assert.deepEqual(compacted.payload.data, { trigger: 'auto', pre_tokens: 180000, post_tokens: 9000 });
  assert.ok(!JSON.stringify(events).includes('continued from a previous conversation'));
});

test('a rewind leaves its abandoned branch out', () => {
  const tr = transcript();
  tr.prompt('first');
  const [answer] = tr.say('msg_a', [text('answer')]);
  tr.prompt('abandoned', {}, { parent: answer.uuid });
  tr.say('msg_x', [text('never seen')]);
  tr.prompt('kept', {}, { parent: answer.uuid });
  tr.say('msg_b', [text('kept answer')]);
  const { events } = translate(tr.text());
  assert.deepEqual(upserts(events).filter((i) => i.kind === 'user_message').map((i) => i.text), ['first', 'kept']);
  assert.ok(!JSON.stringify(events).includes('never seen'));
});

test("Claude Code's own context and command output never become prompts", () => {
  const tr = transcript();
  tr.prompt('<command-name>/review</command-name>\n<command-message>review</command-message>\n<command-args>42</command-args>');
  tr.prompt('<local-command-stdout>Reviewed.</local-command-stdout>');
  tr.prompt('<system-reminder>Skill content</system-reminder>', { isMeta: true });
  tr.say('msg_a', [text('Looking at #42.')]);
  tr.prompt('<bash-input>git status</bash-input>');
  tr.prompt('<bash-stdout>clean</bash-stdout><bash-stderr></bash-stderr>');
  tr.add({ type: 'attachment', attachment: { type: 'date', date: '2026-12-08' } });
  tr.queued({ prompt: '<agent-message from="peer">hi</agent-message>', commandMode: 'prompt', origin: { kind: 'peer' }, isMeta: true });
  const { events } = translate(tr.text());
  assertValid(events);
  assert.deepEqual(upserts(events).filter((i) => i.kind === 'user_message').map((i) => i.text), ['/review 42', '! git status']);
  assert.equal(ofType(events, 'turn.started').length, 2);
});

test("a prompt's images are listed by size and hash, never their bytes", () => {
  const bytes = Buffer.from('not really a png, but bytes all the same');
  const tr = transcript();
  tr.prompt([text('What is this?'), { type: 'image', source: { type: 'base64', media_type: 'image/png', data: bytes.toString('base64') } }]);
  tr.say('msg_a', [text('A screenshot.')]);
  const { events } = translate(tr.text());
  assertValid(events);
  const [user] = upserts(events);
  assert.deepEqual(user.images, [{ media_type: 'image/png', byte_length: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') }]);
  assert.ok(!JSON.stringify(events).includes(bytes.toString('base64')));
});

// --- How turns ended ---

test('an interrupted turn reads back interrupted, its unfinished call too', () => {
  const tr = transcript();
  tr.prompt('run it');
  tr.say('msg_a', [bash('toolu_1', 'sleep 100')]);
  tr.result('toolu_1', "The user doesn't want to proceed with this tool use. The tool use was rejected.", { isError: true, toolDenialKind: 'interrupted' });
  tr.prompt('[Request interrupted by user for tool use]');
  tr.prompt('never mind');
  tr.say('msg_b', [bash('toolu_2', 'ls')]); // Claude Code stopped with this call unanswered
  const { events } = translate(tr.text());
  assertValid(events);
  assert.deepEqual(ofType(events, 'turn.completed').map((e) => e.payload.status), ['interrupted', 'interrupted']);
  assert.deepEqual(ofType(events, 'turn.started').map((e) => e.payload.status), ['interrupted', 'interrupted']);
  const status = Object.fromEntries(finalItems(events).filter((i) => i.kind === 'tool_call').map((i) => [i.tool_name + i.input.command, i.status]));
  assert.deepEqual(status, { 'Bashsleep 100': 'interrupted', Bashls: 'interrupted' });
  // The marker isn't a message of the operator's.
  assert.deepEqual(upserts(events).filter((i) => i.kind === 'user_message').map((i) => i.text), ['run it', 'never mind']);
});

test('a declined call reads back cancelled, and its turn still completed', () => {
  const tr = transcript();
  tr.prompt('clean up');
  tr.say('msg_a', [bash('toolu_1', 'rm -rf build')]);
  tr.result('toolu_1', "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed.",
    { isError: true, toolDenialKind: 'user-rejected' });
  tr.say('msg_b', [text('Stopped.')]);
  const { events } = translate(tr.text());
  assertValid(events);
  assert.equal(finalItems(events).find((i) => i.kind === 'tool_call').status, 'cancelled');
  assert.equal(ofType(events, 'turn.completed')[0].payload.status, 'completed');
});

test("a turn that ended on an API error reads back failed, with the error's class", () => {
  const tr = transcript();
  tr.prompt('hello');
  tr.add({
    type: 'assistant', isApiErrorMessage: true, error: 'server_error',
    message: { id: 'msg_err', role: 'assistant', model: '<synthetic>', content: [text('API Error: 500 Internal server error')] },
  });
  const { events } = translate(tr.text());
  assertValid(events);
  const [done] = ofType(events, 'turn.completed');
  assert.equal(done.payload.status, 'failed');
  assert.equal(done.payload.failure.class, 'provider_error');
  assert.equal(done.payload.failure.message, 'API Error: 500 Internal server error');
  // The synthetic message explains the failure; it isn't a reply.
  assert.deepEqual(upserts(events).filter((i) => i.kind === 'assistant_message'), []);
});

test("a turn's usage and duration come from its records", () => {
  const tr = transcript();
  tr.prompt('go');
  // One message, written one block per record, each with the message's usage.
  tr.say('msg_a', [{ type: 'thinking', thinking: 'hm' }, text('done')], { input_tokens: 100, cache_read_input_tokens: 50, output_tokens: 7 });
  tr.system('turn_duration', { durationMs: 4321 });
  const { events } = translate(tr.text());
  const [done] = ofType(events, 'turn.completed');
  assert.equal(done.payload.duration_ms, 4321);
  assert.deepEqual(done.payload.usage, { total_input_tokens: 150, output_tokens: 7, cache_read_input_tokens: 50 });
  assert.equal('cost_usd' in done.payload, false);
  // A block index counts the message's earlier records.
  assert.deepEqual(upserts(events).filter((i) => i.kind !== 'user_message').map((i) => i.item_id), ['item:claude:msg_a#0', 'item:claude:msg_a#1']);
});

// --- Subagents, notifications, mid-turn messages ---

test("a background subagent's notification settles its row; one never settled ends interrupted", () => {
  const tr = transcript();
  tr.prompt('check both');
  tr.say('msg_a', [
    { type: 'tool_use', id: 'toolu_bg1', name: 'Agent', input: { description: 'Run tests', prompt: 'run', subagent_type: 'general-purpose', run_in_background: true } },
  ]);
  tr.result('toolu_bg1', [text('Async agent launched successfully.')], { toolUseResult: { isAsync: true, status: 'async_launched', agentId: 'a1', description: 'Run tests' } });
  tr.say('msg_b', [{ type: 'tool_use', id: 'toolu_bg2', name: 'Agent', input: { description: 'Lint', prompt: 'lint', subagent_type: 'general-purpose', run_in_background: true } }]);
  tr.result('toolu_bg2', [text('Async agent launched successfully.')], { toolUseResult: { isAsync: true, status: 'async_launched', agentId: 'a2', description: 'Lint' } });
  // Delivered mid-turn: a queued notification.
  tr.queued({ commandMode: 'task-notification', origin: { kind: 'task-notification' },
    prompt: '<task-notification>\n<task-id>a2</task-id>\n<tool-use-id>toolu_bg2</tool-use-id>\n<status>failed</status>\n<summary>Agent "Lint" failed</summary>\n</task-notification>' });
  tr.say('msg_c', [text('Both are running.')]);
  // Delivered between turns: a turn of its own, no operator message in it.
  tr.prompt('<task-notification>\n<task-id>a1</task-id>\n<tool-use-id>toolu_bg1</tool-use-id>\n<output-file>/tmp/a1.output</output-file>\n<status>completed</status>\n<summary>Agent "Run tests" completed</summary>\n</task-notification>',
    { origin: { kind: 'task-notification' }, promptSource: 'system' });
  tr.say('msg_d', [text('The tests pass.')]);
  tr.say('msg_e', [{ type: 'tool_use', id: 'toolu_bg3', name: 'Agent', input: { description: 'Docs', prompt: 'docs', subagent_type: 'general-purpose', run_in_background: true } }]);
  tr.result('toolu_bg3', [text('Async agent launched successfully.')], { toolUseResult: { isAsync: true, status: 'async_launched', agentId: 'a3', description: 'Docs' } });
  const { events } = translate(tr.text());
  assertValid(events);
  const status = Object.fromEntries(finalItems(events).filter((i) => i.kind === 'tool_call').map((i) => [i.input.description, i.status]));
  assert.deepEqual(status, { 'Run tests': 'completed', Lint: 'failed', Docs: 'interrupted' });
  const turns = ofType(events, 'turn.started');
  assert.equal(turns.length, 2);
  assert.equal('user_item_id' in turns[1].payload, false);
  assert.equal(upserts(events).filter((i) => i.kind === 'user_message').length, 1);
});

test('a message the operator sent mid-turn reads back as a steer in that turn', () => {
  const tr = transcript();
  tr.prompt('build it');
  tr.say('msg_a', [bash('toolu_1', 'make')]);
  tr.result('toolu_1', 'ok');
  tr.queued({ commandMode: 'prompt', origin: { kind: 'human' }, prompt: 'and run the tests too' });
  tr.say('msg_b', [text('Built; running the tests.')]);
  const { events } = translate(tr.text());
  assertValid(events);
  const users = upserts(events).filter((i) => i.kind === 'user_message');
  assert.deepEqual(users.map((i) => [i.text, i.delivery, i.status]), [['build it', 'start', 'completed'], ['and run the tests too', 'steer', 'completed']]);
  assert.equal(users[1].turn_id, users[0].turn_id);
  assert.equal(ofType(events, 'turn.started').length, 1);
});

// --- Bounds ---

test('history is bounded at 1,500 events and 16 MiB', () => {
  assert.equal(HISTORY_MAX_EVENTS, 1_500);
  assert.equal(HISTORY_MAX_BYTES, 16 * 1024 * 1024);
  assert.equal(HISTORY_PARTIAL_TEXT, 'Earlier turns are in the transcript only.');
  const out = translate(manyTurns(600).text());
  assertValid(out.events);
  assert.ok(out.events.length <= HISTORY_MAX_EVENTS, `${out.events.length} events`);
  // Four events a turn, and one for the notice.
  assert.equal(out.turnsShown, Math.floor((HISTORY_MAX_EVENTS - 1) / 4));
  assert.equal(out.events.length, out.turnsShown * 4 + 1);
});

test('older turns left out leave one notice first, and the newest turns are kept whole', () => {
  const out = translate(manyTurns(50).text(), { maxEvents: 41 });
  assertValid(out.events);
  assert.equal(out.events.length, 41);
  const [notice] = out.events;
  assert.equal(notice.type, 'notice');
  assert.deepEqual(notice.payload, {
    level: 'info', code: HISTORY_PARTIAL_CODE, text: HISTORY_PARTIAL_TEXT, data: { turns_shown: 10, turns_total: 50 },
  });
  assert.equal(notice.at, out.events[1].at);
  assert.deepEqual(upserts(out.events).filter((i) => i.kind === 'user_message').map((i) => i.text),
    Array.from({ length: 10 }, (_, i) => `prompt ${40 + i}`));
  assert.deepEqual(out.events.map((e) => e.runner_seq), Array.from({ length: 41 }, (_, i) => i + 1));
  assert.equal(ofType(out.events, 'notice').length, 1);
});

test('the byte bound drops older turns too', () => {
  const big = 'x'.repeat(10_000);
  const out = translate(manyTurns(20, () => big).text(), { maxBytes: 60_000 });
  assertValid(out.events);
  const bytes = out.events.reduce((n, e) => n + wireBytes(e), 0);
  assert.ok(bytes <= 60_000, `${bytes} bytes`);
  assert.equal(out.partial, true);
  assert.ok(out.turnsShown >= 1 && out.turnsShown < 20);
  assert.equal(out.events[0].payload.code, HISTORY_PARTIAL_CODE);
});

test('one turn over the bound keeps its prompt and its newest calls, each whole', () => {
  const tr = transcript();
  tr.prompt('do a lot');
  for (let i = 0; i < 100; i++) {
    tr.say(`msg_${i}`, [text(`step ${i}`), bash(`toolu_${i}`, `echo ${i}`)]);
    tr.result(`toolu_${i}`, `${i}`);
  }
  tr.say('msg_end', [text('All done.')]);
  const out = translate(tr.text(), { maxEvents: 41 });
  assertValid(out.events);
  assert.ok(out.events.length <= 41, `${out.events.length} events`);
  assert.deepEqual([out.turnsShown, out.turnsTotal, out.partial], [1, 1, true]);
  assert.equal(out.events[0].payload.code, HISTORY_PARTIAL_CODE);
  assert.equal(upserts(out.events).find((i) => i.kind === 'user_message').text, 'do a lot');
  const items = finalItems(out.events);
  assert.equal(items.at(-1).text, 'All done.');
  // Every call kept has its result, and every message its first block.
  for (const call of items.filter((i) => i.kind === 'tool_call')) assert.equal(call.status, 'completed', call.item_id);
  const calls = new Set(items.filter((i) => i.kind === 'tool_call').map((i) => i.input.command.slice(5)));
  const steps = new Set(items.filter((i) => i.kind === 'assistant_message' && i.text.startsWith('step ')).map((i) => i.text.slice(5)));
  assert.deepEqual(calls, steps);
  assert.ok(calls.has('99'));
});

test('read-back tool output is capped like live output', () => {
  const tr = transcript();
  tr.prompt('print a lot');
  tr.say('msg_a', [bash('toolu_1', 'seq 1 1000')]);
  tr.result('toolu_1', Array.from({ length: 1000 }, (_, i) => `${i + 1}`).join('\n'));
  const { events } = translate(tr.text(), { limits: { maxToolOutputTextBytes: 256 } });
  assertValid(events);
  const call = finalItems(events).find((i) => i.kind === 'tool_call');
  assert.equal(call.output_truncated, true);
  assert.ok(Buffer.byteLength(call.output_text) <= 256);
});

test('an empty transcript gives nothing', () => {
  assert.deepEqual(translate(''), { events: [], turnsShown: 0, turnsTotal: 0, partial: false });
  assert.deepEqual(translate('not json\n{"type":"summary"}\n').events, []);
});

// --- Finding the transcript ---

/** A file system holding only `files` (path → text). */
function fakeFs(files) {
  const dirs = new Map();
  for (const p of Object.keys(files)) {
    const parts = p.split('/');
    for (let i = 1; i < parts.length; i++) {
      const dir = parts.slice(0, i).join('/') || '/';
      if (!dirs.has(dir)) dirs.set(dir, new Set());
      dirs.get(dir).add(parts[i]);
    }
  }
  const reads = [];
  return {
    reads,
    statSync(p) {
      reads.push(p);
      if (p in files) return { isFile: () => true };
      if (dirs.has(p)) return { isFile: () => false };
      throw Object.assign(new Error(`ENOENT: ${p}`), { code: 'ENOENT' });
    },
    readdirSync(p) {
      reads.push(p);
      if (!dirs.has(p)) throw Object.assign(new Error(`ENOENT: ${p}`), { code: 'ENOENT' });
      return [...dirs.get(p)].map((name) => ({ name, isDirectory: () => dirs.has(`${p}/${name}`) }));
    },
    readFileSync(p) {
      reads.push(p);
      if (!(p in files)) throw Object.assign(new Error(`ENOENT: ${p}`), { code: 'ENOENT' });
      return files[p];
    },
  };
}

test("Claude Code's transcript folder is the working directory with every other character a dash", () => {
  assert.equal(projectDirName('/Users/op/Dev2/.crow-managers/6FC520BF-AB'), '-Users-op-Dev2--crow-managers-6FC520BF-AB');
  assert.equal(claudeConfigDir({}, '/home/op'), '/home/op/.claude');
  assert.equal(claudeConfigDir({ CLAUDE_CONFIG_DIR: ' /cfg/work ' }, '/home/op'), '/cfg/work');
  assert.equal(claudeConfigDir({ CLAUDE_CONFIG_DIR: '  ' }, '/home/op'), '/home/op/.claude');
});

test("the transcript is found under the working directory's folder, the account's config, or any project", () => {
  const direct = `/home/op/.claude/projects/-w-acme-api/${CONV}.jsonl`;
  assert.equal(findTranscript({ conversationId: CONV, cwd: '/w/acme.api', home: '/home/op', fsImpl: fakeFs({ [direct]: '' }) }), direct);
  const account = `/cfg/work/projects/-w-acme-api/${CONV}.jsonl`;
  assert.equal(findTranscript({
    conversationId: CONV, cwd: '/w/acme.api', env: { CLAUDE_CONFIG_DIR: '/cfg/work' }, home: '/home/op', fsImpl: fakeFs({ [account]: '', [direct]: '' }),
  }), account);
  const moved = `/home/op/.claude/projects/-w-old-place/${CONV}.jsonl`;
  assert.equal(findTranscript({ conversationId: CONV, cwd: '/w/acme.api', home: '/home/op', fsImpl: fakeFs({ [moved]: '' }) }), moved);
  assert.equal(findTranscript({ conversationId: CONV, cwd: '/w/acme.api', home: '/home/op', fsImpl: fakeFs({}) }), null);
});

test('a conversation id that could name another path is refused before any read', () => {
  const fsImpl = fakeFs({ '/home/op/.claude/projects/x/y.jsonl': '' });
  for (const id of ['../../etc/passwd', '', 'a/b', '.hidden', 42, null]) {
    assert.equal(findTranscript({ conversationId: id, cwd: '/w', home: '/home/op', fsImpl }), null, String(id));
  }
  assert.deepEqual(fsImpl.reads, []);
});

test('importHistory reads the transcript it finds, and throws when there is none', () => {
  const path = `/home/op/.claude/projects/-w/${CONV}.jsonl`;
  const fsImpl = fakeFs({ [path]: fixture('imported-history.jsonl') });
  const out = importHistory({ sessionId: SESSION_ID, conversationId: CONV, cwd: '/w', home: '/home/op', fsImpl });
  assert.equal(out.path, path);
  assert.deepEqual(out.events, readContractFixture('imported-history.json'));
  assert.throws(() => importHistory({ sessionId: SESSION_ID, conversationId: 'missing-1', cwd: '/w', home: '/home/op', fsImpl }),
    /no transcript of conversation missing-1 under \/home\/op\/\.claude\/projects/);
});

test("a transcript holding Claude's messages that reads as no turns throws: its format changed", () => {
  const path = `/home/op/.claude/projects/-w/${CONV}.jsonl`;
  const run = (text) => importHistory({ sessionId: SESSION_ID, conversationId: CONV, cwd: '/w', home: '/home/op', fsImpl: fakeFs({ [path]: text }) });
  const records = fixture('imported-history.jsonl').split('\n').filter(Boolean).map((line) => JSON.parse(line));
  const assistants = records.filter((r) => r.type === 'assistant' && r.isSidechain !== true).length;
  assert.ok(assistants > 0);
  // Records that lost the uuid the walk follows: Claude's messages are all there, no turn is.
  const renamed = records.map(({ uuid, ...r }) => JSON.stringify({ ...r, id: uuid })).join('\n');
  assert.throws(() => run(renamed), (e) => e.code === TRANSCRIPT_FORMAT_CODE
    && e.message === `${path} holds ${assistants} of Claude's messages but none read as a turn: Claude Code's transcript format may have changed`);
  // A transcript with no message of Claude's reads as no turns and says nothing:
  // a conversation of local commands only, or an old subagent's records.
  const quiet = [
    { type: 'summary', summary: 'x', leafUuid: 'u1' },
    { type: 'user', uuid: 'u1', parentUuid: null, timestamp: '2026-12-08T17:00:00.000Z', message: { role: 'user', content: '<local-command-stdout>ok</local-command-stdout>' } },
    { type: 'assistant', uuid: 'u2', parentUuid: null, isSidechain: true, timestamp: '2026-12-08T17:00:01.000Z', message: { id: 'm', role: 'assistant', content: [{ type: 'text', text: 'side' }] } },
  ].map((r) => JSON.stringify(r)).join('\n');
  assert.deepEqual(run(quiet).events, []);
  assert.equal(run('').turnsTotal, 0);
});
