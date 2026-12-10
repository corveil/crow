// node --test — the canonical path (crow#1617): SDK messages through the
// canonical bridge, compared with #1613's golden events and validated against
// its schema. A fake query and a fake clock; no network, no CLI.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import {
  CONTRACT_VERSION, CLAUDE_CAPABILITIES, COALESCE_MS, MAX_BUFFERED_FRAMES, MAX_BUFFERED_PARENTS,
  capToolInput, capOutputText, classifyResult, normalizeTurnUsage, toolKind, requestKind, ids, utf8Prefix, oneLine,
  structuredToolResult, commandResultRepeats, wireBytes, MAX_TOOL_RESULT_BYTES, MAX_TOOL_ITEM_BYTES,
} from './runtime-events.mjs';
import { PROTOCOL_VERSION } from './bridge.mjs';
import {
  SDK_FIXTURES, TRANSCRIPT_FIXTURES, createRunner, fakeClock, fixtureImage, goldenRunners, ofType, payloads, playFixture,
  readContractFixture, readSdkFixture, schemaErrors, sdk, settle, startTurn, uuid, withoutTimes,
} from './fixtures/harness.mjs';

function assertValid(events) {
  for (const e of events) {
    const errors = schemaErrors(e);
    assert.equal(errors, null, `${e.type} fails schema.json: ${JSON.stringify(errors)}\n${JSON.stringify(e)}`);
  }
}

const SCENARIOS = readdirSync(SDK_FIXTURES).filter((f) => f.endsWith('.ndjson') && !f.startsWith('live-'))
  .map((f) => f.replace(/\.ndjson$/, '')).sort();
const TEST_CAPS = { 'truncated-tool': { maxToolInputBytes: 512, maxToolOutputTextBytes: 256 } };

test('every golden scenario of #1613 has an SDK input fixture', () => {
  // A transcript's earlier turns have one in fixtures/transcripts/ instead (runtime-history.test.mjs).
  const fromTranscripts = readdirSync(TRANSCRIPT_FIXTURES).filter((f) => f.endsWith('.jsonl')).map((f) => `${f.replace(/\.jsonl$/, '')}.json`);
  const goldens = readdirSync(new URL('../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/', import.meta.url))
    .filter((f) => f.endsWith('.json') && !['schema.json', 'capabilities-claude.json', 'status-row.json', 'unknown-event.json'].includes(f))
    .filter((f) => !fromTranscripts.includes(f))
    .map((f) => f.replace(/\.json$/, '')).sort();
  assert.deepEqual(SCENARIOS, goldens);
});

for (const name of SCENARIOS) {
  test(`golden: ${name}`, async () => {
    const runners = await playFixture(readSdkFixture(`${name}.ndjson`), { limits: TEST_CAPS[name] });
    const golden = goldenRunners(readContractFixture(`${name}.json`));
    assert.equal(runners.length, golden.length, 'one runner per golden runner');
    runners.forEach((runner, i) => {
      assertValid(runner.events);
      let mine = runner.events.map(withoutTimes);
      let want = golden[i].map(withoutTimes);
      if (name === 'image-message') {
        // The golden's hash is made up; ours must be the hash of the bytes sent.
        const sent = mine[1].payload.images[0];
        assert.equal(sent.sha256, fixtureImage(48213).sha256);
        assert.equal(sent.byte_length, 48213);
        const blank = (es) => es.map((e) => (e.payload.images ? { ...e, payload: { ...e.payload, images: e.payload.images.map((im) => ({ ...im, sha256: '-' })) } } : e));
        mine = blank(mine);
        want = blank(want);
      }
      assert.deepEqual(mine, want);
    });
  });
}

test('the approval scenario hands the SDK an Always-allow result', async () => {
  const [runner] = await playFixture(readSdkFixture('approval-always-allow.ndjson'));
  const result = await runner.results.get('toolu_01ApproveGit1');
  assert.deepEqual(result, {
    behavior: 'allow',
    updatedInput: { command: 'git status --short', description: 'Show working tree status' },
    toolUseID: 'toolu_01ApproveGit1',
    decisionClassification: 'user_permanent',
    updatedPermissions: [{ type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'git status:*' }], behavior: 'allow', destination: 'session' }],
  });
});

test('the image scenario sends the image as a content block with the command id as uuid', async () => {
  const [runner] = await playFixture(readSdkFixture('image-message.ndjson'));
  const [sent] = runner.fake.state.prompts;
  assert.equal(sent.uuid, '0a1b2c3d-aaaa-4a6b-8c7d-000000000011');
  assert.equal('priority' in sent, false);
  assert.deepEqual(sent.message.content[0], { type: 'text', text: 'Why is the sidebar pill gray here?' });
  assert.deepEqual(sent.message.content[1], {
    type: 'image', source: { type: 'base64', media_type: 'image/png', data: fixtureImage(48213).base64 },
  });
});

test('the schema check is not vacuous', () => {
  const ok = readContractFixture('text-only-turn.json')[0];
  assert.equal(schemaErrors(ok), null);
  assert.notEqual(schemaErrors({ ...ok, v: 2 }), null);
  assert.notEqual(schemaErrors({ ...ok, payload: { ...ok.payload, extra: 1 } }), null);
  assert.notEqual(schemaErrors({ ...ok, type: 'item.upserted' }), null);
  assert.notEqual(schemaErrors(readContractFixture('unknown-event.json')[2]), null);
});

test('the capabilities and the contract version are #1613\'s', () => {
  assert.deepEqual(JSON.parse(JSON.stringify(CLAUDE_CAPABILITIES)), readContractFixture('capabilities-claude.json'));
  assert.equal(CONTRACT_VERSION, PROTOCOL_VERSION);
});

test('ids are derived, so two bridges fed the same SDK messages name everything the same', async () => {
  const name = 'subagent.ndjson';
  const a = await playFixture(readSdkFixture(name));
  const b = await playFixture(readSdkFixture(name));
  const strip = (runners) => runners.flatMap((r) => r.events.map(withoutTimes));
  assert.deepEqual(strip(a), strip(b));
  const itemIds = new Set(a[0].events.filter((e) => e.payload.item_id).map((e) => e.payload.item_id));
  assert.ok(itemIds.has('item:claude:toolu_01TaskLaunch1'));
  assert.ok(itemIds.has('item:claude:msg_01ChildText1#0'));
  assert.equal(ids.block('msg_1', 2), 'item:claude:msg_1#2');
  assert.equal(ids.turn('u'), 'turn:claude:u');
  assert.equal(ids.request('t'), 'request:claude:t');
  assert.equal(ids.todoList('t'), 'item:claude:t#todo_list');
});

test('a compaction is a notice', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.system('status', { status: 'compacting' }));
  await runner.fake.push(sdk.system('compact_boundary', { compact_metadata: { trigger: 'auto', pre_tokens: 150000, post_tokens: 9000 } }));
  await runner.fake.push(sdk.system('status', { status: null, compact_result: 'failed', compact_error: 'too big' }));
  assertValid(runner.events);
  const notices = payloads(runner.events, 'notice');
  assert.deepEqual(notices.map((n) => n.code), ['compacting', 'compacted', 'compact_failed']);
  assert.deepEqual(notices[1].data, { trigger: 'auto', pre_tokens: 150000, post_tokens: 9000 });
  assert.equal(notices[1].text, readContractFixture('unknown-event.json')[3].payload.text);
});

test('an API retry is a warning notice with its details', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.system('api_retry', { attempt: 2, max_retries: 10, retry_delay_ms: 4000, error_status: 529, error: 'overloaded' }));
  assertValid(runner.events);
  const [n] = payloads(runner.events, 'notice');
  assert.equal(n.level, 'warning');
  assert.equal(n.code, 'api_retry');
  assert.match(n.text, /529.*4s.*attempt 2 of 10/);
  assert.deepEqual(n.data, { attempt: 2, max_retries: 10, retry_delay_ms: 4000, error_status: 529, error: 'overloaded' });
});

test('session.started carries init, and comes again only when the conversation changes', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.init());
  await runner.fake.push(sdk.init({ session_id: '9d0b6f1e-0000-4000-8000-000000000001' }));
  assertValid(runner.events);
  const started = payloads(runner.events, 'session.started');
  assert.equal(started.length, 2);
  assert.deepEqual(started[0], {
    conversation_id: 'c3a1f9e2-7b4d-4e15-9a0c-2f6d8b1e4a70', harness: 'claude', model: 'claude-opus-5-5',
    permission_mode: 'default', cwd: '/w', harness_version: '2.1.332', sdk_version: '0.3.332', api_key_source: 'none',
    capabilities: JSON.parse(JSON.stringify(CLAUDE_CAPABILITIES)),
  });
  assert.equal(started[1].conversation_id, '9d0b6f1e-0000-4000-8000-000000000001');
  // The first event is always the session; the turn waited for it.
  assert.deepEqual(runner.events.slice(0, 3).map((e) => e.type), ['session.started', 'item.upserted', 'turn.started']);
  assert.deepEqual(runner.events.map((e) => e.runner_seq), runner.events.map((_, i) => i + 1));
});

test('a conversation reset (/clear) announces the new conversation', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push({ type: 'conversation_reset', new_conversation_id: '9d0b6f1e-0000-4000-8000-000000000002', trigger: 'clear', uuid: uuid(90), session_id: 'x' });
  const started = payloads(runner.events, 'session.started');
  assert.equal(started.length, 2);
  assert.equal(started[1].conversation_id, '9d0b6f1e-0000-4000-8000-000000000002');
  assert.equal(started[1].model, 'claude-opus-5-5');
  assertValid(runner.events);
});

test('streamed text is coalesced: at most one delta per item per 50 ms, and the snapshot is the final text', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  await runner.fake.push(sdk.start('msg_c'));
  await runner.fake.push(sdk.blockStart(0, 'thinking'));
  await runner.fake.push(sdk.blockStart(1, 'text'));
  const deltaTimes = [];
  const seen = new Set();
  const words = [];
  for (let i = 0; i < 40; i++) {
    const word = `w${i} `;
    words.push(word);
    await runner.fake.push(sdk.delta(1, word));
    if (i % 2 === 0) await runner.fake.push(sdk.delta(0, `t${i} `, null, 'thinking'));
    clock.advance(7);
    await settle();
    for (const e of ofType(runner.events, 'item.delta')) {
      if (seen.has(e)) continue;
      seen.add(e);
      deltaTimes.push({ item: e.payload.item_id, at: Date.parse(e.at), stream: e.payload.stream });
    }
  }
  await runner.fake.push(sdk.stop(0));
  await runner.fake.push(sdk.stop(1));
  const full = words.join('');
  await runner.fake.push(sdk.assistant('msg_c', [{ type: 'thinking', thinking: 'whole thought' }]));
  await runner.fake.push(sdk.assistant('msg_c', [{ type: 'text', text: full }]));
  assertValid(runner.events);
  for (const item of ['item:claude:msg_c#0', 'item:claude:msg_c#1']) {
    const times = deltaTimes.filter((d) => d.item === item).map((d) => d.at);
    for (let i = 1; i < times.length; i++) assert.ok(times[i] - times[i - 1] >= COALESCE_MS, `${item}: deltas ${times[i - 1]} and ${times[i]}`);
    assert.ok(times.length >= 4 && times.length < 40, `${item}: ${times.length} deltas`);
  }
  const deltas = payloads(runner.events, 'item.delta').filter((d) => d.item_id === 'item:claude:msg_c#1');
  assert.equal(deltas.map((d) => d.text).join(''), full);
  assert.ok(deltas.every((d) => d.stream === 'text'));
  const text = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:msg_c#1');
  assert.equal(text.length, 1);
  assert.deepEqual([text[0].kind, text[0].status, text[0].text], ['assistant_message', 'completed', full]);
  // The thinking is a reasoning item; a snapshot that differs from the stream wins.
  const thinking = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:msg_c#0');
  assert.deepEqual(thinking.map((p) => [p.kind, p.status]), [['reasoning', 'completed'], ['reasoning', 'completed']]);
  assert.equal(thinking.at(-1).text, 'whole thought');
  assert.ok(payloads(runner.events, 'item.delta').some((d) => d.stream === 'thinking'));
});

test('a turn that ends mid-block keeps no coalescer behind', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  for (let n = 0; n < 3; n++) {
    if (n) {
      runner.bridge.handle({ op: 'message', command_id: uuid(10 + n), content: 'again' });
      await settle();
    }
    await runner.fake.push(sdk.start(`msg_cut${n}`));
    await runner.fake.push(sdk.blockStart(0, 'thinking'));
    await runner.fake.push(sdk.delta(0, 'half a thought', null, 'thinking'));
    await runner.fake.push(sdk.blockStart(1, 'text'));
    await runner.fake.push(sdk.delta(1, 'half an answer'));
    assert.equal(runner.bridge.translator.coalescingItems, 2);
    // No content_block_stop and no assistant record: the result cuts both blocks off.
    await runner.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true, errors: ['boom'] }));
    assert.equal(runner.bridge.translator.coalescingItems, 0);
  }
  clock.advance(1000);
  // The cut-off text still reached the reader, and each item ended with its turn.
  const deltas = payloads(runner.events, 'item.delta').filter((d) => d.item_id === 'item:claude:msg_cut0#1');
  assert.equal(deltas.map((d) => d.text).join(''), 'half an answer');
  const last = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:msg_cut0#1').at(-1);
  assert.equal(last.status, 'interrupted');
  assertValid(runner.events);
});

test('unstreamed assistant records are numbered by their place in the message', async () => {
  const runner = createRunner();
  await startTurn(runner);
  // Claude Code writes one block per record, each repeating the message id.
  await runner.fake.push(sdk.assistant('msg_r', [{ type: 'thinking', thinking: 'plan' }]));
  await runner.fake.push(sdk.assistant('msg_r', [{ type: 'text', text: 'answer' }]));
  await runner.fake.push(sdk.assistant('msg_r', [sdk.toolUse('toolu_r', 'Read', { file_path: '/a' })]));
  await runner.fake.push(sdk.assistant('msg_s', [{ type: 'text', text: 'one' }, { type: 'text', text: 'two' }]));
  assertValid(runner.events);
  const upserts = payloads(runner.events, 'item.upserted').filter((p) => p.kind !== 'user_message');
  assert.deepEqual(upserts.map((p) => [p.item_id, p.kind, p.text || p.tool_kind]), [
    ['item:claude:msg_r#0', 'reasoning', 'plan'],
    ['item:claude:msg_r#1', 'assistant_message', 'answer'],
    ['item:claude:toolu_r', 'tool_call', 'file_read'],
    ['item:claude:msg_s#0', 'assistant_message', 'one'],
    ['item:claude:msg_s#1', 'assistant_message', 'two'],
  ]);
});

test('tool rows carry the full input and result, cut only over the caps', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const big = 'x'.repeat(5000);
  const edit = { file_path: '/w/a.swift', old_string: big, new_string: big + 'y', replace_all: false };
  await runner.fake.push(sdk.assistant('msg_e', [sdk.toolUse('toolu_e', 'Edit', edit)]));
  const out = 'line\n'.repeat(2000);
  await runner.fake.push(sdk.toolResult('toolu_e', [{ type: 'text', text: out }]));
  assertValid(runner.events);
  const [running, done] = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:toolu_e');
  assert.deepEqual(running.input, edit);
  assert.equal(running.input_truncated, undefined);
  assert.equal(done.output_text, out);
  assert.equal(done.status, 'completed');
  assert.equal(done.is_error, false);
});

test('the caps keep an input\'s shape and cut text on a code point boundary', () => {
  const input = { file_path: '/a', old_string: 'é'.repeat(300), new_string: '🙂'.repeat(300), n: 3, flags: [true, null] };
  const { input: cut, truncated } = capToolInput(input, 400);
  assert.equal(truncated, true);
  assert.deepEqual(Object.keys(cut), Object.keys(input));
  assert.equal(cut.file_path, '/a');
  assert.equal(cut.n, 3);
  assert.deepEqual(cut.flags, [true, null]);
  assert.ok(Buffer.byteLength(JSON.stringify(cut)) <= 400);
  assert.ok(!cut.new_string.includes('�') && cut.new_string.length % 2 === 0);
  // The largest cut that fits: one more byte per long string would not.
  assert.ok(Buffer.byteLength(JSON.stringify(capToolInput(input, 401).input)) <= 401);
  assert.deepEqual(capToolInput({ a: 'short' }, 400), { input: { a: 'short' }, truncated: false });
  assert.deepEqual(capToolInput({ k: 'x'.repeat(100) }, 5), { input: undefined, truncated: true });
  assert.deepEqual(capOutputText('ab€cd', 4), { text: 'ab', truncated: true });
  assert.deepEqual(capOutputText('abc', 4), { text: 'abc', truncated: false });
  assert.equal(utf8Prefix('a🙂b', 4), 'a');
  assert.equal(utf8Prefix('a🙂b', 5), 'a🙂');
});

test('tool kinds and request kinds', () => {
  assert.deepEqual(['Bash', 'Read', 'Edit', 'Write', 'MultiEdit', 'NotebookEdit', 'Grep', 'Glob', 'WebFetch', 'WebSearch',
    'Task', 'Agent', 'AskUserQuestion', 'mcp__github__get_issue', 'TodoWrite', 'ExitPlanMode'].map(toolKind),
  ['command', 'file_read', 'file_change', 'file_change', 'file_change', 'file_change', 'search', 'search', 'web', 'web',
    'task', 'task', 'question', 'mcp', 'other', 'other']);
  assert.deepEqual(['Bash', 'Read', 'Grep', 'Edit', 'AskUserQuestion', 'WebFetch', 'mcp__x__y', 'ExitPlanMode'].map(requestKind),
    ['command', 'file_read', 'file_read', 'file_change', 'user_input', 'permission', 'permission', 'permission']);
});

test('TodoWrite keeps one list until it is done; the next list gets a new id', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const write = async (id, todos) => {
    await runner.fake.push(sdk.assistant(`msg_${id}`, [sdk.toolUse(id, 'TodoWrite', { todos })]));
    await runner.fake.push(sdk.toolResult(id, 'Todos have been modified successfully.'));
  };
  await write('todo_1', [{ content: 'A', status: 'in_progress', activeForm: 'Doing A' }, { content: 'B', status: 'pending', activeForm: 'Doing B' }]);
  await write('todo_2', [{ content: 'A', status: 'completed', activeForm: 'Doing A' }, { content: 'B', status: 'completed', activeForm: 'Doing B' }]);
  await write('todo_3', [{ content: 'C', status: 'pending', activeForm: 'Doing C' }]);
  assertValid(runner.events);
  const lists = payloads(runner.events, 'item.upserted').filter((p) => p.kind === 'todo_list');
  assert.deepEqual(lists.map((l) => [l.item_id, l.status]), [
    ['item:claude:todo_1#todo_list', 'running'], ['item:claude:todo_1#todo_list', 'completed'], ['item:claude:todo_3#todo_list', 'running'],
  ]);
  assert.deepEqual(lists[0].todos[0], { content: 'A', status: 'in_progress', active_form: 'Doing A' });
  // The TodoWrite call is still a tool row.
  assert.ok(payloads(runner.events, 'item.upserted').some((p) => p.item_id === 'item:claude:todo_1' && p.tool_kind === 'other'));
});

test('TaskCreate and TaskUpdate results update the same list', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('c1', 'TaskCreate', { subject: 'Write tests', description: 'd', activeForm: 'Writing tests' })]));
  await runner.fake.push(sdk.toolResult('c1', 'Task #1 created successfully: Write tests', { tool_use_result: { task: { id: '1', subject: 'Write tests' } } }));
  await runner.fake.push(sdk.assistant('m2', [sdk.toolUse('c2', 'TaskCreate', { subject: 'Ship', description: 'd' })]));
  await runner.fake.push(sdk.toolResult('c2', 'Task #2 created successfully: Ship'));
  await runner.fake.push(sdk.assistant('m3', [sdk.toolUse('u1', 'TaskUpdate', { taskId: '1', status: 'in_progress' })]));
  await runner.fake.push(sdk.toolResult('u1', 'Updated task #1 status'));
  await runner.fake.push(sdk.assistant('m4', [sdk.toolUse('u2', 'TaskUpdate', { taskId: '2', status: 'deleted' })]));
  await runner.fake.push(sdk.toolResult('u2', 'Updated task #2 deleted'));
  assertValid(runner.events);
  const lists = payloads(runner.events, 'item.upserted').filter((p) => p.kind === 'todo_list');
  assert.ok(lists.every((l) => l.item_id === 'item:claude:c1#todo_list'));
  assert.deepEqual(lists.map((l) => l.todos.map((t) => `${t.content}:${t.status}`)), [
    ['Write tests:pending'], ['Write tests:pending', 'Ship:pending'], ['Write tests:in_progress', 'Ship:pending'], ['Write tests:in_progress'],
  ]);
  assert.equal(lists[0].todos[0].active_form, 'Writing tests');
});

test('a tool call carries its structured result in the contract\'s shape (crow#1628)', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const call = async (id, name, input, content, extra = {}) => {
    await runner.fake.push(sdk.assistant(`msg_${id}`, [sdk.toolUse(id, name, input)]));
    await runner.fake.push(sdk.toolResult(id, content, extra));
  };
  const whole = 'x'.repeat(5000);
  const editInput = { file_path: '/w/a.txt', old_string: 'a\n', new_string: 'b\n', replace_all: false };
  await call('e1', 'Edit', editInput, 'The file /w/a.txt has been updated.', { tool_use_result: {
    filePath: '/w/a.txt', oldString: 'a\n', newString: 'b\n', originalFile: whole, userModified: false, replaceAll: false,
    structuredPatch: [{ oldStart: 1, oldLines: 1, newStart: 1, newLines: 1, lines: ['-a', '+b'] }, { bogus: true }],
    gitDiff: { filename: 'a.txt', status: 'modified', additions: 1, deletions: 1, changes: 2, patch: whole },
  } });
  await call('w1', 'Write', { file_path: '/w/new.txt', content: 'one\ntwo\n' }, 'File created successfully at: /w/new.txt',
    { tool_use_result: { type: 'create', filePath: '/w/new.txt', content: 'one\ntwo\n', structuredPatch: [], originalFile: null } });
  await call('m1', 'MultiEdit', { file_path: '/w/b.txt', edits: [{ old_string: 'x', new_string: 'y' }] }, 'Applied 1 edit to /w/b.txt',
    { tool_use_result: { filePath: '/w/b.txt', structuredPatch: [{ oldStart: 4, oldLines: 1, newStart: 4, newLines: 1, lines: ['-x', '+y'] }] } });
  await call('n1', 'NotebookEdit', { notebook_path: '/w/n.ipynb', cell_id: 'c1', new_source: 'b', edit_mode: 'replace' }, 'Updated cell c1',
    { tool_use_result: { new_source: 'b', old_source: 'a', cell_id: 'c1', cell_type: 'code', language: 'python',
      edit_mode: 'replace', notebook_path: '/w/n.ipynb', original_file: whole, updated_file: whole } });
  await call('b1', 'Bash', { command: 'make' }, 'built\nwarn', { tool_use_result: {
    stdout: 'built', stderr: 'warn', interrupted: false, isImage: false, noOutputExpected: false } });
  await call('b2', 'Bash', { command: 'false' }, 'Exit code 1', { is_error: true, tool_use_result: 'Error: Exit code 1' });
  await call('s1', 'WebSearch', { query: 'crow' }, 'Web search results for query: "crow"', { tool_use_result: {
    query: 'crow', durationSeconds: 1,
    results: ['Some commentary.', { tool_use_id: 'srv_1', content: [{ title: 'Crow', url: 'https://example.com', snippet: 's' }, { title: 'No url' }] }],
  } });
  await call('r1', 'Read', { file_path: '/w/a.txt' }, '1\ta', { tool_use_result: { type: 'text', file: { filePath: '/w/a.txt', content: 'a' } } });
  await call('f1', 'WebFetch', { url: 'https://example.com', prompt: 'p' }, 'answer', { tool_use_result: { code: 200, url: 'https://example.com', result: 'answer' } });
  assertValid(runner.events);
  const done = new Map(payloads(runner.events, 'item.upserted')
    .filter((p) => p.kind === 'tool_call' && p.status !== 'running')
    .map((p) => [p.item_id.slice('item:claude:'.length), p]));
  assert.deepEqual(done.get('e1').result, { type: 'file_change', change: 'update', file_path: '/w/a.txt',
    hunks: [{ old_start: 1, old_lines: 1, new_start: 1, new_lines: 1, lines: ['-a', '+b'] }] });
  assert.deepEqual(done.get('e1').input, editInput, 'the input stays whole');
  assert.equal(done.get('e1').result_truncated, undefined);
  assert.deepEqual(done.get('w1').result, { type: 'file_change', change: 'create', file_path: '/w/new.txt', hunks: [] });
  assert.deepEqual(done.get('m1').result.hunks[0].lines, ['-x', '+y']);
  assert.deepEqual(done.get('n1').result, { type: 'notebook_edit', file_path: '/w/n.ipynb', new_source: 'b', old_source: 'a', edit_mode: 'replace' });
  assert.deepEqual(done.get('b1').result, { type: 'command', stdout: 'built', stderr: 'warn', interrupted: false });
  assert.equal(done.get('b1').output_text, 'built\nwarn', 'the text result is still there');
  assert.equal(done.get('b2').status, 'failed');
  assert.equal('result' in done.get('b2'), false, 'an error string is not a structured result');
  assert.deepEqual(done.get('s1').result, { type: 'web_search', query: 'crow', links: [{ title: 'Crow', url: 'https://example.com' }] });
  for (const id of ['r1', 'f1']) assert.equal('result' in done.get(id), false, `${id} has no typed result`);
  // Nothing of the whole files rides along.
  assert.ok(!JSON.stringify([...done.values()].map((p) => p.result)).includes(whole));
});

test('a structured result over its cap is cut like an input and flagged', async () => {
  const runner = createRunner({ limits: { maxToolResultBytes: 200 } });
  await startTurn(runner);
  const stdout = 'line\n'.repeat(100);
  await runner.fake.push(sdk.assistant('msg_big', [sdk.toolUse('big', 'Bash', { command: 'yes line | head -100' })]));
  await runner.fake.push(sdk.toolResult('big', stdout, { tool_use_result: { stdout, stderr: 'e', interrupted: false } }));
  assertValid(runner.events);
  const item = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:big').pop();
  assert.equal(item.result_truncated, true);
  assert.equal(item.result.type, 'command');
  assert.equal(item.result.stderr, 'e');
  assert.ok(stdout.startsWith(item.result.stdout) && item.result.stdout.length < stdout.length);
  assert.ok(Buffer.byteLength(JSON.stringify(item.result)) <= 200);
  assert.equal(item.output_truncated, undefined, 'the text result has its own cap');
});

test('a result flags what its hunks can\'t say: held for review, or no diff (crow#1628)', () => {
  const patch = [{ oldStart: 1, oldLines: 1, newStart: 1, newLines: 1, lines: ['-a', '+b'] }];
  const hunks = [{ old_start: 1, old_lines: 1, new_start: 1, new_lines: 1, lines: ['-a', '+b'] }];
  // Held for review instead of written: the hunks are the proposal.
  assert.deepEqual(structuredToolResult('Edit', { filePath: '/w/a', structuredPatch: patch, originalFile: 'a\n', staged: true }),
    { type: 'file_change', change: 'update', file_path: '/w/a', hunks, staged: true });
  assert.equal('staged' in structuredToolResult('Edit', { filePath: '/w/a', structuredPatch: patch, staged: false }), false);
  // An Edit always changes something: no hunks means the diff wasn't made.
  assert.equal(structuredToolResult('Edit', { filePath: '/w/a', structuredPatch: [], originalFile: 'a\n' }).diff_unavailable, true);
  assert.equal(structuredToolResult('MultiEdit', { filePath: '/w/a', structuredPatch: [{ bogus: 1 }] }).diff_unavailable, true);
  // A Write over a file too large to include, or whose diff timed out.
  assert.equal(structuredToolResult('Write', { type: 'update', filePath: '/w/a', content: 'b\n', structuredPatch: [], originalFile: null })
    .diff_unavailable, true);
  assert.equal(structuredToolResult('Write', { type: 'update', filePath: '/w/a', content: 'b\n', structuredPatch: [], originalFile: 'a\n' })
    .diff_unavailable, true);
  // A Write that changed nothing, and a created file, have no hunks and no flag.
  assert.deepEqual(structuredToolResult('Write', { type: 'update', filePath: '/w/a', content: 'a\n', structuredPatch: [], originalFile: 'a\n' }),
    { type: 'file_change', change: 'update', file_path: '/w/a', hunks: [] });
  assert.deepEqual(structuredToolResult('Write', { type: 'create', filePath: '/w/a', content: 'a\n', structuredPatch: [], originalFile: null }),
    { type: 'file_change', change: 'create', file_path: '/w/a', hunks: [] });
  assert.equal('diff_unavailable' in structuredToolResult('Edit', { filePath: '/w/a', structuredPatch: patch }), false);
});

test('a command\'s image data reads [image], and a result that repeats its text isn\'t kept (crow#1628)', async () => {
  const data = 'data:image/png;base64,' + 'A'.repeat(4000);
  assert.deepEqual(structuredToolResult('Bash', { stdout: data, stderr: 'note', interrupted: false, isImage: true }),
    { type: 'command', stdout: '[image]', stderr: 'note', interrupted: false });
  assert.equal(commandResultRepeats({ type: 'command', stdout: '\nfile\n\n', stderr: '', interrupted: false }, 'file'), true);
  assert.equal(commandResultRepeats({ type: 'command', stdout: '  indented\n', stderr: '', interrupted: false }, 'indented'), false);
  assert.equal(commandResultRepeats({ type: 'command', stdout: 'a', stderr: 'b', interrupted: false }, 'a\nb'), false);
  assert.equal(commandResultRepeats({ type: 'command', stdout: 'a', stderr: '', interrupted: true }, 'a'), false);
  assert.equal(commandResultRepeats({ type: 'file_change', hunks: [] }, ''), false);

  const runner = createRunner();
  await startTurn(runner);
  const call = async (id, input, content, result) => {
    await runner.fake.push(sdk.assistant(`msg_${id}`, [sdk.toolUse(id, 'Bash', input)]));
    await runner.fake.push(sdk.toolResult(id, content, { tool_use_result: result }));
  };
  await call('img', { command: 'cat a.png' }, [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'AAAA' } }],
    { stdout: data, stderr: '', interrupted: false, isImage: true });
  await call('ls', { command: 'ls' }, 'a\nb', { stdout: 'a\nb\n', stderr: '', interrupted: false });
  await call('warn', { command: 'make' }, 'a\nwarn', { stdout: 'a', stderr: 'warn', interrupted: false });
  assertValid(runner.events);
  const done = new Map(payloads(runner.events, 'item.upserted')
    .filter((p) => p.kind === 'tool_call' && p.status !== 'running')
    .map((p) => [p.item_id.slice('item:claude:'.length), p]));
  assert.equal(done.get('img').output_text, '[image]');
  assert.equal('result' in done.get('img'), false, 'the image result only repeats [image]');
  assert.ok(!JSON.stringify(runner.events).includes('A'.repeat(100)), 'no image data is kept');
  assert.equal('result' in done.get('ls'), false, 'stdout alone repeats the text');
  assert.deepEqual(done.get('warn').result, { type: 'command', stdout: 'a', stderr: 'warn', interrupted: false });
});

test('a result gets only the room the rest of its item leaves, so the item still fits a frame (crow#1628)', async () => {
  assert.equal(wireBytes({ p: 'a/b' }), JSON.stringify({ p: 'a/b' }).length + 1, 'crowd escapes each /');
  const maxItem = 6_000;
  const runner = createRunner({ limits: { maxToolItemBytes: maxItem } });
  await startTurn(runner);
  const write = async (id, content) => {
    const path = `/w/${id}.txt`;
    const lines = content.split('\n');
    await runner.fake.push(sdk.assistant(`msg_${id}`, [sdk.toolUse(id, 'Write', { file_path: path, content })]));
    await runner.fake.push(sdk.toolResult(id, `The file ${path} has been updated.`, { tool_use_result: {
      type: 'update', filePath: path, content, originalFile: '',
      structuredPatch: [{ oldStart: 1, oldLines: 0, newStart: 1, newLines: lines.length, lines: lines.map((l) => '+' + l) }],
    } }));
  };
  const line = (n) => Array.from({ length: n }, (_, i) => `line ${i} of a/b`).join('\n');
  await write('small', line(20)); // ~350 bytes of input: the whole result fits
  await write('large', line(200)); // ~3.5 KB of input: the result is cut to what's left
  await write('full', line(400)); // ~7 KB of input: no room at all
  assertValid(runner.events);
  const done = new Map(payloads(runner.events, 'item.upserted')
    .filter((p) => p.kind === 'tool_call' && p.status !== 'running')
    .map((p) => [p.item_id.slice('item:claude:'.length), p]));
  assert.equal(done.get('small').result_truncated, undefined);
  assert.equal(done.get('small').result.hunks[0].lines.length, 20);
  assert.equal(done.get('large').result_truncated, true);
  assert.equal(done.get('large').result.type, 'file_change', 'cut, not dropped');
  assert.ok(wireBytes(done.get('large')) <= maxItem, `the item stays within its budget (${wireBytes(done.get('large'))})`);
  assert.equal(done.get('full').result_truncated, true);
  assert.equal('result' in done.get('full'), false, 'no room: left out, flagged');
});

test('structuredToolResult ignores what it does not know', () => {
  assert.equal(structuredToolResult('Bash', 'Error: Exit code 1'), undefined);
  assert.equal(structuredToolResult('Bash', { interrupted: true }), undefined);
  assert.equal(structuredToolResult('Edit', { filePath: '/w/a' }), undefined);
  assert.equal(structuredToolResult('Grep', { filenames: [] }), undefined);
  assert.equal(structuredToolResult('mcp__x__y', { stdout: 'a', stderr: '' }), undefined);
  assert.deepEqual(structuredToolResult('Bash', { stdout: 'a' }), { type: 'command', stdout: 'a', stderr: '', interrupted: false });
  assert.equal(MAX_TOOL_RESULT_BYTES, 262_144);
  assert.equal(MAX_TOOL_ITEM_BYTES, 917_504);
});

test('subagent frames wait for their task, then land in its thread', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_A', 'Agent', { description: 'look', prompt: 'p', subagent_type: 'Explore' })]));
  await runner.fake.push(sdk.assistant('c1', [{ type: 'text', text: 'child says' }], 'toolu_A'));
  await runner.fake.push(sdk.assistant('c2', [sdk.toolUse('toolu_c', 'Grep', { pattern: 'x' })], 'toolu_A'));
  const before = runner.events.length;
  assert.equal(runner.bridge.translator.bufferedParents, 1);
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', tool_use_id: 'toolu_A', description: 'look' }));
  assertValid(runner.events);
  const released = runner.events.slice(before).map((e) => e.payload);
  assert.deepEqual(released.map((p) => [p.item_id, p.parent_item_id]), [
    ['item:claude:c1#0', 'item:claude:toolu_A'], ['item:claude:toolu_c', 'item:claude:toolu_A'],
  ]);
  assert.equal(runner.bridge.translator.bufferedParents, 0);
  // Running subagents can be counted from the events: task rows that are running.
  const running = () => {
    const latest = new Map();
    for (const p of payloads(runner.events, 'item.upserted')) latest.set(p.item_id, p);
    return Array.from(latest.values()).filter((p) => p.tool_kind === 'task' && p.status === 'running').length;
  };
  assert.equal(running(), 1);
  await runner.fake.push(sdk.system('task_notification', { task_id: 'k1', tool_use_id: 'toolu_A', status: 'completed', summary: 'found it', output_file: '' }));
  assert.equal(running(), 0);
  const finished = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:toolu_A').at(-1);
  assert.deepEqual([finished.status, finished.output_text], ['completed', 'found it']);
  // The launch's own result still updates the row's text.
  await runner.fake.push(sdk.toolResult('toolu_A', [{ type: 'text', text: 'the full report' }]));
  const last = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:toolu_A').at(-1);
  assert.deepEqual([last.status, last.output_text], ['completed', 'the full report']);
  assertValid(runner.events);
});

test('a background subagent keeps running past its launch result until its notification', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_B', 'Agent', { description: 'bg', prompt: 'p', run_in_background: true })]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'k2', tool_use_id: 'toolu_B', description: 'bg' }));
  await runner.fake.push(sdk.toolResult('toolu_B', 'Async agent launched successfully.'));
  await runner.fake.push(sdk.result());
  const statusOf = () => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:toolu_B').at(-1).status;
  assert.equal(statusOf(), 'running');
  assert.equal(payloads(runner.events, 'turn.completed')[0].status, 'completed');
  await runner.fake.push(sdk.system('task_notification', { task_id: 'k2', tool_use_id: 'toolu_B', status: 'failed', summary: 'broke', output_file: '' }));
  assert.equal(statusOf(), 'failed');
  assertValid(runner.events);
});

test('frames for unregistered subagents are capped at 64 parents and 256 frames each', async () => {
  const runner = createRunner();
  await startTurn(runner);
  for (let i = 0; i < MAX_BUFFERED_PARENTS + 1; i++) {
    await runner.fake.push(sdk.assistant(`c${i}`, [{ type: 'text', text: 'x' }], `toolu_p${i}`));
  }
  assert.equal(runner.bridge.translator.bufferedParents, MAX_BUFFERED_PARENTS);
  for (let i = 0; i < MAX_BUFFERED_FRAMES + 3; i++) {
    await runner.fake.push(sdk.assistant(`d${i}`, [{ type: 'text', text: `frame ${i}` }], 'toolu_p64'));
  }
  await runner.fake.push(sdk.assistant('m', [sdk.toolUse('toolu_p64', 'Agent', { description: 'd', prompt: 'p' })]));
  const before = runner.events.length;
  await runner.fake.push(sdk.system('task_started', { task_id: 'k', tool_use_id: 'toolu_p64', description: 'd' }));
  const texts = runner.events.slice(before).map((e) => e.payload.text);
  assert.equal(texts.length, MAX_BUFFERED_FRAMES);
  assert.equal(texts.at(-1), `frame ${MAX_BUFFERED_FRAMES + 2}`);
  const dropped = payloads(runner.events, 'notice').filter((n) => n.code === 'subagent_frames_dropped');
  assert.deepEqual(dropped.map((n) => n.data.parent_item_id), ['item:claude:toolu_p0', 'item:claude:toolu_p64']);
  assertValid(runner.events);
});

test('context usage comes from the stream; once the window is known it updates live', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.start('m1', { input_tokens: 5, cache_read_input_tokens: 1000, cache_creation_input_tokens: 200, output_tokens: 1 }));
  await runner.fake.push(sdk.messageDelta({ output_tokens: 50 }));
  // A subagent's own model calls don't fill the main context.
  await runner.fake.push(sdk.system('task_started', { task_id: 'k', tool_use_id: 'toolu_s' }));
  await runner.fake.push(sdk.start('c1', { input_tokens: 90000, output_tokens: 1 }, 'toolu_s'));
  assert.equal(ofType(runner.events, 'usage.updated').length, 0);
  await runner.fake.push(sdk.result({ modelUsage: { 'claude-opus-5-5': { contextWindow: 200000 } } }));
  await runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'more' });
  await settle();
  await runner.fake.push(sdk.start('m2', { input_tokens: 5, cache_read_input_tokens: 1300, cache_creation_input_tokens: 0, output_tokens: 1 }));
  await runner.fake.push(sdk.messageDelta({ output_tokens: 10 }));
  await runner.fake.push(sdk.result({ modelUsage: { 'claude-opus-5-5': { contextWindow: 200000 } } }));
  assertValid(runner.events);
  const updates = ofType(runner.events, 'usage.updated');
  assert.deepEqual(updates.map((e) => e.payload.context), [
    { used_tokens: 1255, window_tokens: 200000 }, { used_tokens: 1315, window_tokens: 200000 },
  ]);
  // The second came live, before its turn completed; the turn end didn't repeat it.
  const i = runner.events.indexOf(updates[1]);
  assert.equal(runner.events[i - 1].type, 'turn.started');
  assert.equal(runner.events[i + 1].type, 'turn.completed');
});

test('turn usage adds every result of the turn up; cost is per turn', async () => {
  assert.deepEqual(normalizeTurnUsage([
    { input_tokens: 10, cache_read_input_tokens: 100, cache_creation_input_tokens: 5, output_tokens: 7, output_tokens_details: { thinking_tokens: 3 } },
    { input_tokens: 1, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 2 },
  ]), { total_input_tokens: 116, cache_read_input_tokens: 100, cache_creation_input_tokens: 5, output_tokens: 9, reasoning_output_tokens: 3 });
  assert.deepEqual(normalizeTurnUsage([undefined]), { total_input_tokens: 0, output_tokens: 0 });
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.result({ total_cost_usd: 0.05 }));
  await runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'again' });
  await settle();
  await runner.fake.push(sdk.result({ total_cost_usd: 0.08 }));
  assert.deepEqual(payloads(runner.events, 'turn.completed').map((p) => p.cost_usd), [0.05, 0.03]);
});

test('results are classified into the contract\'s failure classes', () => {
  const ok = classifyResult({ subtype: 'success', is_error: false });
  assert.deepEqual(ok, { status: 'completed' });
  const cases = [
    [{ subtype: 'success', is_error: true, api_error_status: 401, result: 'Invalid API key · Please run /login' }, 'permission_error', 'authentication_error', false],
    [{ subtype: 'success', is_error: true, api_error_status: 403, result: 'API Error: 403 forbidden' }, 'permission_error', 'permission_error', false],
    [{ subtype: 'success', is_error: true, api_error_status: 429, result: 'API Error: 429' }, 'usage_limit', 'rate_limit_error', true],
    [{ subtype: 'success', is_error: true, api_error_status: 400, result: 'API Error: 400 bad' }, 'validation_error', 'invalid_request_error', false],
    [{ subtype: 'success', is_error: true, api_error_status: 529, result: 'API Error: 529 overloaded' }, 'provider_error', 'overloaded_error', true],
    [{ subtype: 'success', is_error: true, api_error_status: 500, result: 'API Error: 500' }, 'provider_error', 'api_error', true],
    [{ subtype: 'success', is_error: true, terminal_reason: 'prompt_too_long', result: 'Prompt is too long' }, 'validation_error', 'prompt_too_long', false],
    [{ subtype: 'error_max_turns', is_error: true, errors: [] }, 'unknown', 'error_max_turns', undefined],
    [{ subtype: 'error_during_execution', is_error: true, errors: ['boom'] }, 'unknown', 'error_during_execution', undefined],
  ];
  for (const [result, cls, code, retryable] of cases) {
    const { status, failure } = classifyResult(result);
    assert.equal(status, 'failed', JSON.stringify(result));
    assert.equal(failure.class, cls, JSON.stringify(result));
    assert.equal(failure.code, code, JSON.stringify(result));
    assert.equal(failure.retryable, retryable, JSON.stringify(result));
    assert.ok(failure.message.length >= 1);
  }
  const auth = classifyResult({ subtype: 'success', is_error: true, result: '' }, { assistantError: 'authentication_failed', assistantErrorText: 'Please run /login' });
  assert.deepEqual([auth.failure.class, auth.failure.message], ['permission_error', 'Please run /login']);
  const billing = classifyResult({ subtype: 'success', is_error: true, result: 'Credit balance is too low' }, { assistantError: 'billing_error' });
  assert.deepEqual([billing.failure.class, billing.failure.retryable], ['usage_limit', false]);
  assert.deepEqual(classifyResult({ subtype: 'error_during_execution', is_error: true }, { interruptRequested: true }), { status: 'interrupted' });
  assert.deepEqual(classifyResult({ subtype: 'success', is_error: false, terminal_reason: 'completed' }, { interruptRequested: true }), { status: 'completed' });
  // Failure text never carries a credential.
  assert.equal(oneLine('bad key sk-ant-api03-SECRETSECRET\nretry'), 'bad key [redacted] retry');
  assert.equal(oneLine('Authorization: Bearer abcdefghijkl'), 'Authorization: [redacted]');
});

test('a rate-limit burst is one update; a blocking limit is announced once', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  const reset = Date.parse('2026-12-08T21:00:00.000Z') / 1000;
  await runner.fake.push({ type: 'rate_limit_event', rate_limit_info: { status: 'rejected', resetsAt: reset, rateLimitType: 'five_hour', utilization: 1 }, uuid: uuid(9), session_id: 's' });
  await runner.fake.push({ type: 'rate_limit_event', rate_limit_info: { status: 'allowed', rateLimitType: 'seven_day', utilization: 0.2 }, uuid: uuid(10), session_id: 's' });
  clock.advance(COALESCE_MS);
  await runner.fake.push({ type: 'rate_limit_event', rate_limit_info: { status: 'rejected', resetsAt: reset, rateLimitType: 'five_hour', utilization: 1 }, uuid: uuid(11), session_id: 's' });
  clock.advance(COALESCE_MS);
  assertValid(runner.events);
  const updates = payloads(runner.events, 'usage.updated');
  assert.equal(updates.length, 2);
  assert.deepEqual(updates[0].rate_limits.map((r) => r.window), ['five_hour', 'seven_day']);
  assert.deepEqual(updates[0].rate_limits[1], { window: 'seven_day', status: 'allowed', used_percent: 20 });
  assert.equal(payloads(runner.events, 'notice').filter((n) => n.code === 'usage_limit').length, 1);
  // Overage in use: rejected, but nothing is blocked.
  const other = createRunner();
  await startTurn(other);
  await other.fake.push({ type: 'rate_limit_event', rate_limit_info: { status: 'rejected', rateLimitType: 'five_hour', overageStatus: 'allowed', isUsingOverage: true }, uuid: uuid(12), session_id: 's' });
  await other.fake.push(sdk.result());
  assert.equal(payloads(other.events, 'notice').length, 0);
  assert.equal(payloads(other.events, 'turn.completed')[0].status, 'completed');
});
