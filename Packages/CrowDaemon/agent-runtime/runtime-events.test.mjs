// node --test — the canonical path (crow#1617): SDK messages through the
// canonical bridge, compared with #1613's golden events and validated against
// its schema. A fake query and a fake clock; no network, no CLI.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import {
  CONTRACT_VERSION, CAPABILITIES, CLAUDE_CAPABILITIES, CODEX_CAPABILITIES, ANTIGRAVITY_CAPABILITIES, GROK_CAPABILITIES, OPENCODE_CAPABILITIES, COALESCE_MS, HARNESSES, MAX_BUFFERED_FRAMES, MAX_BUFFERED_PARENTS,
  apiRetryUsageLimit, capToolInput, capOutputText, classifyResult, normalizeTurnUsage, usageResponseRateLimits, toolKind, requestKind, ids, utf8Prefix, oneLine,
  structuredToolResult, commandResultRepeats, wireBytes, MAX_TOOL_RESULT_BYTES, MAX_TOOL_ITEM_BYTES, MAX_TOOL_PROGRESS_CHARS,
  TASK_END_GRACE_MS, WAKE_WINDOW_MS, taskKind, commandProgram, MAX_SUGGESTION_CHARS,
} from './runtime-events.mjs';
import { PROTOCOL_VERSION } from './bridge.mjs';
import {
  CONV, SDK_FIXTURES, TRANSCRIPT_FIXTURES, createRunner, fakeClock, fixtureImage, goldenRunners, ofType, payloads, playFixture,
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
    .filter((f) => f.endsWith('.json') && !['schema.json', 'capabilities-claude.json', 'capabilities-codex.json', 'capabilities-opencode.json', 'capabilities-grok.json', 'capabilities-antigravity.json', 'status-row.json', 'unknown-event.json'].includes(f))
    .filter((f) => !fromTranscripts.includes(f))
    // Codex's goldens pair with its runner transcripts instead (codex-runner.test.mjs).
    .filter((f) => !f.startsWith('codex-'))
    // And OpenCode's with its own (opencode-runner.test.mjs).
    .filter((f) => !f.startsWith('opencode-'))
    // And Grok Build's with its recordings (grok-profile.test.mjs).
    .filter((f) => !f.startsWith('grok-'))
    // And Antigravity's with its own (antigravity-profile.test.mjs).
    .filter((f) => !f.startsWith('antigravity-'))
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

// Codex (crow#1868) and OpenCode (crow#2036) are known harnesses, each with its own set, on the same contract.
test('codex, opencode, grok and antigravity are known harnesses, and their capabilities are the golden sets', () => {
  assert.deepEqual(JSON.parse(JSON.stringify(CODEX_CAPABILITIES)), readContractFixture('capabilities-codex.json'));
  assert.deepEqual(JSON.parse(JSON.stringify(OPENCODE_CAPABILITIES)), readContractFixture('capabilities-opencode.json'));
  assert.deepEqual(JSON.parse(JSON.stringify(GROK_CAPABILITIES)), readContractFixture('capabilities-grok.json'));
  assert.deepEqual(JSON.parse(JSON.stringify(ANTIGRAVITY_CAPABILITIES)), readContractFixture('capabilities-antigravity.json'));
  assert.deepEqual(HARNESSES, readContractFixture('schema.json').$defs.harness.enum);
  // One set per known harness, and each one valid where the schema puts it.
  assert.deepEqual(Object.keys(CAPABILITIES), [...HARNESSES]);
  for (const harness of HARNESSES) {
    const started = {
      v: CONTRACT_VERSION, session_id: '5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21', at: '2026-12-08T19:00:00.000Z',
      type: 'session.started', payload: { conversation_id: 'c', harness, capabilities: CAPABILITIES[harness] },
    };
    assert.equal(schemaErrors(started), null, harness);
  }
  // A harness the schema doesn't name is refused: producers are strict.
  const unknown = {
    v: CONTRACT_VERSION, session_id: '5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21', at: '2026-12-08T19:00:00.000Z',
    type: 'session.started', payload: { conversation_id: 'c', harness: 'later', capabilities: CLAUDE_CAPABILITIES },
  };
  assert.notEqual(schemaErrors(unknown), null);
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

test('an API retry that waits for a usage limit says which and when, and a turn that fails at it is blocked (Agent SDK 0.3.348)', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  const reset = Date.parse('2026-12-08T21:00:00.000Z') / 1000;
  await runner.fake.push(sdk.system('api_retry', { attempt: 1, max_retries: 10, retry_delay_ms: 60000, error_status: 429,
    error: 'rate_limit', usage_limit: { rate_limit_type: 'five_hour', resets_at: reset } }));
  const [n] = payloads(runner.events, 'notice');
  assert.equal(n.code, 'api_retry');
  assert.match(n.text, /^Usage limit reached; .*retries in 60s \(attempt 1 of 10\)\. It resets at 21:00 UTC\.$/);
  assert.deepEqual(n.data.usage_limit, { rate_limit_type: 'five_hour', resets_at: '2026-12-08T21:00:00.000Z' });
  // Still a retry, never crowd's `usage_limit` notice: Claude Code is waiting, not stopped.
  assert.equal(payloads(runner.events, 'notice').filter((p) => p.code === 'usage_limit').length, 0);
  await runner.fake.push(sdk.result({ subtype: 'success', is_error: true, api_error_status: 429, result: 'API Error: 429' }));
  const [done] = payloads(runner.events, 'turn.completed');
  assert.deepEqual([done.failure.class, done.failure.retryable, done.failure.reset_at],
    ['usage_limit', false, '2026-12-08T21:00:00.000Z']);
  assertValid(runner.events);
  // Absent, or with nothing usable in it, it is an ordinary retry.
  assert.equal(apiRetryUsageLimit(undefined), null);
  assert.equal(apiRetryUsageLimit({ resets_at: 'soon' }), null);
  assert.deepEqual(apiRetryUsageLimit({ resets_at: reset }), { resets_at: '2026-12-08T21:00:00.000Z' });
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
  assert.equal(MAX_TOOL_PROGRESS_CHARS, 1_000);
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
  const released = runner.events.slice(before).filter((e) => e.type !== 'task.updated').map((e) => e.payload);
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
  const texts = runner.events.slice(before).filter((e) => e.type !== 'task.updated').map((e) => e.payload.text);
  assert.equal(texts.length, MAX_BUFFERED_FRAMES);
  assert.equal(texts.at(-1), `frame ${MAX_BUFFERED_FRAMES + 2}`);
  const dropped = payloads(runner.events, 'notice').filter((n) => n.code === 'subagent_frames_dropped');
  assert.deepEqual(dropped.map((n) => n.data.parent_item_id), ['item:claude:toolu_p0', 'item:claude:toolu_p64']);
  assertValid(runner.events);
});

// --- the harness's tasks (crow#1695) ---

const latestItem = (runner, toolUseId) => payloads(runner.events, 'item.upserted')
  .filter((p) => p.item_id === `item:claude:${toolUseId}`).at(-1);
const latestTask = (runner, taskId) => payloads(runner.events, 'task.updated').filter((p) => p.task_id === taskId).at(-1);
const T0 = Date.parse('2026-12-08T19:20:00.000Z');
/** `background_tasks_changed`: the whole live set, as [task_id, description, task_type, extra] entries. */
const level = (...entries) => sdk.system('background_tasks_changed', {
  tasks: entries.map(([task_id, description, task_type = 'local_bash', extra = {}]) => ({ task_id, task_type, description, start_time: T0, ...extra })),
});
const notify = (taskId, status, extra = {}) => sdk.system('task_notification', { task_id: taskId, status, output_file: '', ...extra });

/** A Bash call run in the background, in the order Claude Code sends it: the set, task_started, the launch result. */
async function launchCommand(runner, { toolUseId = 'toolu_bg', taskId = 'b1', command = 'make parity', description = 'Run the parity gates', runId } = {}) {
  const input = { command, run_in_background: true, ...(description ? { description } : {}) };
  const said = description || command;
  const run = runId ? { run_id: runId } : {};
  await runner.fake.push(sdk.assistant(`m_${toolUseId}`, [sdk.toolUse(toolUseId, 'Bash', input)]));
  await runner.fake.push(level([taskId, said, 'local_bash', run]));
  await runner.fake.push(sdk.system('task_started', { task_id: taskId, tool_use_id: toolUseId, task_type: 'local_bash', description: said, is_backgrounded: true, ...run }));
  await runner.fake.push(sdk.toolResult(toolUseId, `Command running in background with ID: ${taskId}.`,
    { tool_use_result: { stdout: '', stderr: '', interrupted: false, backgroundTaskId: taskId } }));
}

/** A turn Claude starts on its own: no user frame, the stream just starts. `result` adds to its result (an `origin`). */
async function selfStartedTurn(runner, id, result = {}) {
  await runner.fake.push(sdk.init());
  await runner.fake.push(sdk.start(id));
  await runner.fake.push(sdk.assistant(id, [{ type: 'text', text: 'Read it.' }]));
  await runner.fake.push(sdk.result(result));
  return payloads(runner.events, 'turn.started').at(-1);
}

test('task kinds come from the task type, and from the launching tool where the type does not tell', () => {
  assert.equal(taskKind('local_bash', 'Bash'), 'shell');
  assert.equal(taskKind('local_bash', 'Monitor'), 'monitor');
  assert.equal(taskKind('monitor_mcp'), 'monitor');
  assert.equal(taskKind('local_agent', 'Agent'), 'subagent');
  assert.equal(taskKind(undefined, 'Task'), 'subagent');
  assert.equal(taskKind('local_workflow'), 'workflow');
  assert.equal(taskKind('dream'), 'other');
  assert.equal(taskKind(undefined, undefined), 'other');
  assert.equal(commandProgram('cd /repo && API_TOKEN=x env npm test -- --grep slow'), 'npm');
  assert.equal(commandProgram('/usr/local/bin/pytest -q'), 'pytest');
  assert.equal(commandProgram('  '), null);
});

test('a background command is a shell task; its call runs past its launch and its turn, then takes the task\'s end', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await launchCommand(runner);
  await runner.fake.push(sdk.result());
  assert.equal(payloads(runner.events, 'turn.completed')[0].status, 'completed');
  const launched = latestItem(runner, 'toolu_bg');
  assert.equal(launched.status, 'running');
  assert.match(launched.output_text, /running in background/);
  assert.equal(launched.completed_at, undefined);
  const { started_at: startedAt, ...task } = latestTask(runner, 'b1');
  assert.equal(startedAt, new Date(T0).toISOString());
  assert.deepEqual(task, {
    task_id: 'b1', kind: 'shell', status: 'running', description: 'Run the parity gates', item_id: 'item:claude:toolu_bg', is_backgrounded: true,
  });
  assert.deepEqual(runner.bridge.translator.liveTasks.map((t) => t.task_id), ['b1']);
  // task_updated says it is over; the notification says how.
  await runner.fake.push(sdk.system('task_updated', { task_id: 'b1', patch: { status: 'completed', end_time: T0 + 4000 } }));
  assert.equal(latestTask(runner, 'b1').status, 'running');
  const summary = 'Background command "Run the parity gates" completed (exit code 0)';
  await runner.fake.push(notify('b1', 'completed', { tool_use_id: 'toolu_bg', summary, duration_ms: 4200 }));
  await runner.fake.push(level());
  const ended = latestTask(runner, 'b1');
  assert.deepEqual([ended.status, ended.summary, ended.usage], ['completed', summary, { duration_ms: 4200 }]);
  assert.ok(ended.ended_at);
  const item = latestItem(runner, 'toolu_bg');
  assert.deepEqual([item.status, item.output_text, item.is_error], ['completed', summary, false]);
  assert.ok(item.completed_at);
  assert.deepEqual(runner.bridge.translator.liveTasks, []);
  assert.deepEqual(runner.bridge.translator.held, { items: 0, requests: 0, streams: 0 });
  assertValid(runner.events);
});

test('a command with no description of its own is named by its program in its task and its summary', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const command = 'API_TOKEN=abc123 npm test -- --grep "slow suite"';
  await launchCommand(runner, { command, description: null });
  assert.equal(latestTask(runner, 'b1').description, 'npm');
  await runner.fake.push(notify('b1', 'failed', { tool_use_id: 'toolu_bg', summary: `Background command "${command}" failed with exit code 1` }));
  const ended = latestTask(runner, 'b1');
  assert.deepEqual([ended.status, ended.summary], ['failed', 'Background command "npm" failed with exit code 1']);
  const item = latestItem(runner, 'toolu_bg');
  assert.deepEqual([item.status, item.output_text, item.is_error], ['failed', ended.summary, true]);
  // Claude Code cuts a long one to 1,000 characters and marks the cut: still the command.
  const long = `pytest ${'tests/unit/test_module.py '.repeat(60).trim()}`;
  const clipped = `${long.slice(0, 1000)}… [+${long.length - 1000} chars]`;
  await runner.fake.push(sdk.assistant('m2', [sdk.toolUse('toolu_long', 'Bash', { command: long, run_in_background: true })]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'b2', tool_use_id: 'toolu_long', task_type: 'local_bash', description: clipped, is_backgrounded: true }));
  assert.equal(latestTask(runner, 'b2').description, 'pytest');
  for (const p of payloads(runner.events, 'task.updated')) assert.doesNotMatch(JSON.stringify(p), /abc123|slow suite|test_module/);
  assertValid(runner.events);
});

test('a command task whose call is not known yet goes by a neutral label, never by its command line', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  const command = 'curl -H "X-Trace: 1" https://example.test/hook --data payload=1';
  // The set announces it, and task_started comes after the hold.
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_curl', 'Bash', { command, run_in_background: true })]));
  await runner.fake.push(level(['c1', command]));
  clock.advance(COALESCE_MS + 10);
  await settle();
  assert.equal(latestTask(runner, 'c1').description, 'a command');
  await runner.fake.push(sdk.system('task_started', { task_id: 'c1', tool_use_id: 'toolu_curl', task_type: 'local_bash', description: command, is_backgrounded: true }));
  assert.equal(latestTask(runner, 'c1').description, 'curl');
  // A subagent's own call waits with its frames for the subagent's task_started; the call's task starts first.
  await runner.fake.push(sdk.assistant('m2', [sdk.toolUse('toolu_A', 'Agent', { description: 'Post the hook', prompt: 'p' })]));
  await runner.fake.push(sdk.assistant('c2', [sdk.toolUse('toolu_child', 'Bash', { command, run_in_background: true })], 'toolu_A'));
  await runner.fake.push(sdk.system('task_started', { task_id: 'c2', tool_use_id: 'toolu_child', task_type: 'local_bash', description: command, is_backgrounded: true, parent_task_id: 'k1' }));
  assert.equal(latestTask(runner, 'c2').description, 'a command');
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', tool_use_id: 'toolu_A', task_type: 'local_agent', description: 'Post the hook' }));
  assert.deepEqual([latestTask(runner, 'c2').description, latestTask(runner, 'c2').parent_task_id], ['curl', 'k1']);
  // A call never seen: its summary says what its description says.
  await runner.fake.push(sdk.system('task_started', { task_id: 'c3', tool_use_id: 'toolu_unseen', task_type: 'local_bash', description: command, is_backgrounded: true }));
  await runner.fake.push(notify('c3', 'completed', { tool_use_id: 'toolu_unseen', summary: `Background command "${command}" completed (exit code 0)` }));
  assert.deepEqual([latestTask(runner, 'c3').description, latestTask(runner, 'c3').summary],
    ['a command', 'Background command "a command" completed (exit code 0)']);
  for (const p of payloads(runner.events, 'task.updated')) assert.doesNotMatch(JSON.stringify(p), /example\.test|--data|X-Trace/);
  assertValid(runner.events);
});

test('a task a resumed process closes as unfinished_at_resume ends with its type and wakes no turn (Agent SDK 0.3.337)', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await launchCommand(runner);
  await runner.fake.push(sdk.result());
  // One this runner saw: it ends as the notification says, and starts nothing.
  await runner.fake.push(notify('b1', 'stopped', { reason: 'unfinished_at_resume' }));
  assert.equal(latestTask(runner, 'b1').status, 'stopped');
  assert.deepEqual(runner.bridge.translator.liveTasks, []);
  // One an earlier process ran: its end was recorded when that process ended.
  const before = runner.events.length;
  await runner.fake.push(notify('a9', 'failed', { reason: 'unfinished_at_resume', task_type: 'local_agent' }));
  assert.equal(runner.events.length, before);
  // The next turn Claude starts is not taken for either task's wake.
  const next = await selfStartedTurn(runner, 'w1', { origin: { kind: 'peer', from: 'other' } });
  assert.equal(next.cause, undefined);
  assert.deepEqual(payloads(runner.events, 'turn.completed').at(-1).cause, { kind: 'other' });
  assertValid(runner.events);
});

test('a self-started turn\'s result says what began it, and turn.completed carries that cause', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await launchCommand(runner, { runId: 'r-b1' });
  // Its notification comes while the turn is still open: no wake is inferred.
  await runner.fake.push(notify('b1', 'completed', { run_id: 'r-b1', tool_use_id: 'toolu_bg', summary: 'done' }));
  await runner.fake.push(sdk.result());
  const origin = { kind: 'task-notification', producer: 'session-task' };
  const lastCompleted = () => payloads(runner.events, 'turn.completed').at(-1);
  assert.equal((await selfStartedTurn(runner, 'w1', { origin: { ...origin, runId: 'r-b1' } })).cause, undefined);
  assert.deepEqual(lastCompleted().cause, { kind: 'task_notification', task_id: 'b1' });
  // A Monitor's event wakes Claude with no task ending: only the result says so.
  assert.equal((await selfStartedTurn(runner, 'w2', { origin })).cause, undefined);
  assert.deepEqual(lastCompleted().cause, { kind: 'task_notification' });
  // With no run id, the result confirms the inferred task.
  await startTurn(runner, { id: uuid(2) });
  await launchCommand(runner, { toolUseId: 'toolu_bg2', taskId: 'b2' });
  await runner.fake.push(sdk.result());
  await runner.fake.push(notify('b2', 'completed', { tool_use_id: 'toolu_bg2', summary: 'done' }));
  assert.deepEqual((await selfStartedTurn(runner, 'w3', { origin })).cause, { kind: 'task_notification', task_id: 'b2' });
  assert.deepEqual(lastCompleted().cause, { kind: 'task_notification', task_id: 'b2' });
  // A scheduled prompt or a peer's message is no task's wake; an operator's turn has no cause.
  await selfStartedTurn(runner, 'w4', { origin: { ...origin, subkind: 'scheduled-trigger' } });
  assert.deepEqual(lastCompleted().cause, { kind: 'other' });
  await selfStartedTurn(runner, 'w5', { origin: { kind: 'peer', from: 'other' } });
  assert.deepEqual(lastCompleted().cause, { kind: 'other' });
  await startTurn(runner, { id: uuid(3) });
  await runner.fake.push(sdk.result({ origin }));
  assert.equal(lastCompleted().cause, undefined);
  // A result that says otherwise replaces the inferred wake.
  await startTurn(runner, { id: uuid(4) });
  await launchCommand(runner, { toolUseId: 'toolu_bg3', taskId: 'b3' });
  await runner.fake.push(sdk.result());
  await runner.fake.push(notify('b3', 'completed', { tool_use_id: 'toolu_bg3', summary: 'done' }));
  const w6 = await selfStartedTurn(runner, 'w6', { origin: { ...origin, subkind: 'scheduled-trigger' } });
  assert.deepEqual([w6.cause, lastCompleted().cause], [{ kind: 'task_notification', task_id: 'b3' }, { kind: 'other' }]);
  // A task with a run id has it on its own notification: a delivery without
  // one (a plugin's, say) woke this turn, not that task.
  await startTurn(runner, { id: uuid(5) });
  await launchCommand(runner, { toolUseId: 'toolu_bg4', taskId: 'b4', runId: 'r-b4' });
  await runner.fake.push(sdk.result());
  await runner.fake.push(notify('b4', 'completed', { run_id: 'r-b4', tool_use_id: 'toolu_bg4', summary: 'done' }));
  const w7 = await selfStartedTurn(runner, 'w7', { origin });
  assert.deepEqual([w7.cause, lastCompleted().cause], [{ kind: 'task_notification', task_id: 'b4' }, { kind: 'task_notification' }]);
  assert.deepEqual(new Set(payloads(runner.events, 'turn.completed').map((p) => p.cause && p.cause.kind)),
    new Set([undefined, 'task_notification', 'other']));
  assertValid(runner.events);
});

test('a Monitor is a monitor task though Claude Code runs it as local_bash; stopping it ends it as stopped', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_mon', 'Monitor', { command: 'tail -f build.log', description: 'Watch the build log' })]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'mon1', tool_use_id: 'toolu_mon', task_type: 'local_bash', description: 'Watch the build log', is_backgrounded: true }));
  await runner.fake.push(sdk.toolResult('toolu_mon', 'Monitor started.', { tool_use_result: { taskId: 'mon1', timeoutMs: 300000, persistent: false } }));
  assert.deepEqual([latestTask(runner, 'mon1').kind, latestItem(runner, 'toolu_mon').status], ['monitor', 'running']);
  await runner.fake.push(sdk.system('task_updated', { task_id: 'mon1', patch: { status: 'killed' } }));
  await runner.fake.push(notify('mon1', 'stopped', { tool_use_id: 'toolu_mon', summary: 'Monitor "Watch the build log" stopped' }));
  await runner.fake.push(sdk.result());
  const ended = latestTask(runner, 'mon1');
  assert.deepEqual([ended.status, ended.summary], ['stopped', 'Monitor "Watch the build log" stopped']);
  assert.ok(ended.ended_at);
  assert.equal(latestItem(runner, 'toolu_mon').status, 'interrupted');
  // It ended inside a turn: the next turn Claude starts is not its wake.
  assert.equal((await selfStartedTurn(runner, 'w1')).cause, undefined);
  assertValid(runner.events);
});

test('a task gone from the background set waits for its notification, then ends as completed with no summary', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  await launchCommand(runner);
  await runner.fake.push(sdk.result());
  // The set empties before the notification comes.
  await runner.fake.push(level());
  clock.advance(TASK_END_GRACE_MS - 1);
  await settle();
  assert.equal(latestTask(runner, 'b1').status, 'running');
  assert.equal(latestItem(runner, 'toolu_bg').status, 'running');
  clock.advance(1);
  await settle();
  const ended = latestTask(runner, 'b1');
  assert.deepEqual([ended.status, ended.summary], ['completed', undefined]);
  assert.equal(latestItem(runner, 'toolu_bg').status, 'completed');
  // A notification after all still says how it ended, and wakes Claude.
  await runner.fake.push(notify('b1', 'failed', { tool_use_id: 'toolu_bg', summary: 'Background command "Run the parity gates" failed with exit code 2' }));
  assert.deepEqual([latestTask(runner, 'b1').status, latestTask(runner, 'b1').summary],
    ['failed', 'Background command "Run the parity gates" failed with exit code 2']);
  assert.deepEqual((await selfStartedTurn(runner, 'w1')).cause, { kind: 'task_notification', task_id: 'b1' });
  // A task back in the set was not over: the end its absence suggested is dropped.
  await startTurn(runner, { id: uuid(2) });
  await launchCommand(runner, { toolUseId: 'toolu_bg2', taskId: 'b2' });
  await runner.fake.push(level());
  await runner.fake.push(level(['b2', 'Run the parity gates']));
  clock.advance(TASK_END_GRACE_MS * 2);
  await settle();
  assert.equal(latestTask(runner, 'b2').status, 'running');
  // task_updated alone ends it too, after the same wait.
  await runner.fake.push(sdk.system('task_updated', { task_id: 'b2', patch: { status: 'killed' } }));
  clock.advance(TASK_END_GRACE_MS);
  await settle();
  assert.equal(latestTask(runner, 'b2').status, 'stopped');
  assertValid(runner.events);
});

test('a notification after an assumed end corrects the call that launched the task too', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  await launchCommand(runner);
  await runner.fake.push(sdk.result());
  // The set empties, and the grace runs out with no notification: assumed completed.
  await runner.fake.push(level());
  clock.advance(TASK_END_GRACE_MS + 10);
  await settle();
  const assumed = latestItem(runner, 'toolu_bg');
  assert.deepEqual([assumed.status, assumed.is_error], ['completed', false]);
  // It failed after all: the call takes the failure and its summary, and
  // keeps when it ended, as the task does.
  clock.advance(1000);
  await runner.fake.push(notify('b1', 'failed', { tool_use_id: 'toolu_bg', summary: 'exit code 2' }));
  const failed = latestItem(runner, 'toolu_bg');
  assert.deepEqual([failed.status, failed.is_error, failed.output_text], ['failed', true, 'exit code 2']);
  assert.equal(failed.completed_at, assumed.completed_at);
  assert.equal(failed.completed_at, latestTask(runner, 'b1').ended_at);
  assert.equal(failed.input.command, 'make parity');
  // Nothing corrects it twice.
  const count = runner.events.filter((e) => e.type === 'item.upserted').length;
  await runner.fake.push(notify('b1', 'completed', { tool_use_id: 'toolu_bg', summary: 'done' }));
  assert.equal(runner.events.filter((e) => e.type === 'item.upserted').length, count);
  assert.equal(latestItem(runner, 'toolu_bg').status, 'failed');

  // A patch's assumed failure, corrected to a completion: the call's
  // is_error is its launch's again, and its output the summary.
  await startTurn(runner, { id: uuid(2) });
  await launchCommand(runner, { toolUseId: 'toolu_bg2', taskId: 'b2' });
  await runner.fake.push(sdk.system('task_updated', { task_id: 'b2', patch: { status: 'failed' } }));
  clock.advance(TASK_END_GRACE_MS + 10);
  await settle();
  assert.deepEqual([latestItem(runner, 'toolu_bg2').status, latestItem(runner, 'toolu_bg2').is_error], ['failed', true]);
  await runner.fake.push(notify('b2', 'completed', { tool_use_id: 'toolu_bg2', summary: 'all green' }));
  const fixed = latestItem(runner, 'toolu_bg2');
  assert.deepEqual([fixed.status, fixed.is_error, fixed.output_text], ['completed', false, 'all green']);
  assert.equal(latestTask(runner, 'b2').status, 'completed');

  // With no summary, the call keeps its launch's output.
  await startTurn(runner, { id: uuid(3) });
  await launchCommand(runner, { toolUseId: 'toolu_bg3', taskId: 'b3' });
  await runner.fake.push(sdk.result());
  await runner.fake.push(level());
  clock.advance(TASK_END_GRACE_MS + 10);
  await settle();
  await runner.fake.push(notify('b3', 'stopped', { tool_use_id: 'toolu_bg3' }));
  const stopped = latestItem(runner, 'toolu_bg3');
  assert.deepEqual([stopped.status, stopped.is_error, stopped.output_text],
    ['interrupted', false, 'Command running in background with ID: b3.']);
  assertValid(runner.events);
});

test('an ambient task is tracked but never wakes a turn', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.result());
  await runner.fake.push(level(['w0', 'Live session updates', 'monitor_ws']));
  await runner.fake.push(sdk.system('task_started', { task_id: 'w0', task_type: 'monitor_ws', description: 'Live session updates', skip_transcript: true }));
  // The next set leaves `ambient` out; skip_transcript said it already.
  await runner.fake.push(level(['w0', 'Live session updates', 'monitor_ws']));
  const task = latestTask(runner, 'w0');
  assert.deepEqual([task.kind, task.ambient, task.item_id], ['monitor', true, undefined]);
  await runner.fake.push(notify('w0', 'completed', { summary: '', skip_transcript: true }));
  assert.equal(latestTask(runner, 'w0').status, 'completed');
  assert.equal((await selfStartedTurn(runner, 'w1')).cause, undefined);
  assertValid(runner.events);
});

test('a turn Claude starts to read a task\'s notification records it as its cause; no other turn does', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  await launchCommand(runner);
  await runner.fake.push(sdk.result());
  await runner.fake.push(notify('b1', 'completed', { tool_use_id: 'toolu_bg', summary: 'done' }));
  clock.advance(300);
  await settle();
  const wake = await selfStartedTurn(runner, 'w1');
  assert.deepEqual(wake.cause, { kind: 'task_notification', task_id: 'b1' });
  assert.equal(wake.user_item_id, undefined);
  assert.equal(payloads(runner.events, 'turn.started')[0].cause, undefined);
  // A message the operator sends first takes the turn: no cause, and none left for later.
  await startTurn(runner, { id: uuid(2) });
  await launchCommand(runner, { toolUseId: 'toolu_bg2', taskId: 'b2' });
  await runner.fake.push(sdk.result());
  await runner.fake.push(notify('b2', 'completed', { tool_use_id: 'toolu_bg2', summary: 'done' }));
  await startTurn(runner, { id: uuid(3) });
  await runner.fake.push(sdk.result());
  assert.equal(payloads(runner.events, 'turn.started').at(-1).cause, undefined);
  assert.equal((await selfStartedTurn(runner, 'w2')).cause, undefined);
  // A turn long after the notification is not its wake.
  await startTurn(runner, { id: uuid(4) });
  await launchCommand(runner, { toolUseId: 'toolu_bg3', taskId: 'b3' });
  await runner.fake.push(sdk.result());
  await runner.fake.push(notify('b3', 'completed', { tool_use_id: 'toolu_bg3', summary: 'done' }));
  clock.advance(WAKE_WINDOW_MS + 1);
  await settle();
  assert.equal((await selfStartedTurn(runner, 'w3')).cause, undefined);
  assertValid(runner.events);
});

test('a frame from an older run of a task is late; a newer run starts the task over', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', run_id: 'r2', task_type: 'local_workflow', description: 'Release checks' }));
  await runner.fake.push(notify('k1', 'failed', { run_id: 'r1', summary: 'old run' }));
  await runner.fake.push(sdk.system('task_progress', { task_id: 'k1', run_id: 'r1', description: 'old', usage: { total_tokens: 1 } }));
  const task = latestTask(runner, 'k1');
  assert.deepEqual([task.kind, task.status, task.run_id, task.description, task.usage], ['workflow', 'running', 'r2', 'Release checks', undefined]);
  await runner.fake.push(notify('k1', 'completed', { run_id: 'r2', summary: 'all green', usage: { total_tokens: 900, tool_uses: 4, duration_ms: 1200 } }));
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', run_id: 'r3', task_type: 'local_workflow', description: 'Release checks again' }));
  const rerun = latestTask(runner, 'k1');
  assert.deepEqual([rerun.status, rerun.run_id, rerun.summary, rerun.usage], ['running', 'r3', undefined, undefined]);
  // A task's progress keeps its latest description, tool and usage.
  await runner.fake.push(sdk.system('task_progress', { task_id: 'k1', run_id: 'r3', description: 'Checking tags', last_tool_name: 'Bash', usage: { total_tokens: 300, tool_uses: 1, duration_ms: 50 } }));
  const progressed = latestTask(runner, 'k1');
  assert.deepEqual([progressed.description, progressed.last_tool_name, progressed.usage],
    ['Checking tags', 'Bash', { total_tokens: 300, tool_uses: 1, duration_ms: 50 }]);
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
  assert.equal(oneLine(`bad key crv_machine_${'0f'.repeat(24)} refused`), 'bad key [redacted] refused');
  assert.equal(oneLine('bad key sk-citadel-TESTTESTTEST refused'), 'bad key [redacted] refused');
});

test('a turn in which Claude ended the conversation fails and says so (Agent SDK 0.3.357)', async () => {
  const failure = { class: 'unknown', code: 'conversation_ended', retryable: false,
    message: 'Claude ended this conversation. Start a new session, or send /clear, to continue.' };
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.result({ subtype: 'success', is_error: false, terminal_reason: 'conversation_ended', result: 'Goodbye.' }));
  const [done] = payloads(runner.events, 'turn.completed');
  assert.deepEqual([done.status, done.failure], ['failed', failure]);
  assertValid(runner.events);
  // The same however Claude Code flags it, and when an interrupt was on its way.
  const ended = { subtype: 'success', is_error: true, terminal_reason: 'conversation_ended', result: '' };
  assert.deepEqual(classifyResult(ended), { status: 'failed', failure });
  assert.deepEqual(classifyResult(ended, { interruptRequested: true }), { status: 'failed', failure });
});

test('a turn auto mode ended because it could not check an action fails as a permission error that says so (Claude Code 2.1.337)', () => {
  const one = classifyResult({ subtype: 'success', is_error: true, terminal_reason: 'completed', result: 'I could not run it.',
    permission_denials: [{ tool_name: 'Bash', tool_use_id: 'toolu_1', tool_input: { command: 'ls' }, auto_mode_unchecked: 'no_verdict' }] });
  assert.deepEqual(one, { status: 'failed', failure: { class: 'permission_error', code: 'auto_mode_unchecked', retryable: false,
    message: 'Auto mode refused one Bash call without checking it: its safety check gave no verdict.' } });
  const two = classifyResult({ subtype: 'success', is_error: true, result: 'Done.', permission_denials: [
    { tool_name: 'Bash', tool_use_id: 'toolu_1', tool_input: {}, auto_mode_unchecked: 'no_check_in_session' },
    { tool_name: 'Write', tool_use_id: 'toolu_2', tool_input: {}, auto_mode_unchecked: 'nobody_to_ask' },
    // A plain denial (a deny rule, the classifier's no) isn't one of them.
    { tool_name: 'Edit', tool_use_id: 'toolu_3', tool_input: {} },
  ] });
  assert.equal(two.failure.message, 'Auto mode refused 2 calls (Bash, Write) without checking them.');
  // An API error that ended the turn still names the turn's failure.
  const api = classifyResult({ subtype: 'success', is_error: true, api_error_status: 529, result: 'API Error: 529',
    permission_denials: [{ tool_name: 'Bash', tool_use_id: 'toolu_1', tool_input: {}, auto_mode_unchecked: 'no_verdict' }] });
  assert.equal(api.failure.class, 'provider_error');
  // Denials without the field leave the turn as it was.
  const plain = classifyResult({ subtype: 'success', is_error: true, result: 'Nope.',
    permission_denials: [{ tool_name: 'Bash', tool_use_id: 'toolu_1', tool_input: {} }] });
  assert.deepEqual([plain.failure.class, plain.failure.message], ['unknown', 'Nope.']);
  assert.deepEqual(classifyResult({ subtype: 'success', is_error: false,
    permission_denials: [{ tool_name: 'Bash', tool_use_id: 'toolu_1', tool_input: {}, auto_mode_unchecked: 'no_verdict' }] }), { status: 'completed' });
});

test('the usage answer shows utilization_precise and keys rejected off utilization (Agent SDK 0.3.335)', () => {
  const limits = usageResponseRateLimits({ rate_limits_available: true, rate_limits: {
    five_hour: { utilization: 42, utilization_precise: 41.7, resets_at: '2026-12-08T21:00:00Z' },
    seven_day: { utilization: 100, utilization_precise: 99.9, resets_at: null },
    seven_day_opus: { utilization: 12, utilization_precise: null, resets_at: null },
  } });
  assert.deepEqual(limits, [
    { window: 'five_hour', status: 'allowed', used_percent: 41.7, resets_at: '2026-12-08T21:00:00.000Z' },
    { window: 'seven_day', status: 'rejected', used_percent: 99.9 },
    { window: 'seven_day_opus', status: 'allowed', used_percent: 12 },
  ]);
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

// --- suggested next message (crow#1734) ---

const suggestion = (text, n = 40) => ({ type: 'prompt_suggestion', suggestion: text, uuid: uuid(n), session_id: CONV });

test('a suggestion after a turn names that turn; an empty one goes nowhere', async () => {
  const runner = createRunner();
  const id = await startTurn(runner);
  await runner.fake.push(sdk.result());
  await runner.fake.push(suggestion('   '));
  await runner.fake.push(suggestion('  Run the tests  '));
  assertValid(runner.events);
  assert.deepEqual(payloads(runner.events, 'suggestion.updated'), [{ text: 'Run the tests', turn_id: `turn:claude:${id}` }]);
  // It comes after the turn it follows.
  const types = runner.events.map((e) => e.type);
  assert.ok(types.indexOf('suggestion.updated') > types.indexOf('turn.completed'));
});

test('a suggestion that comes once the next turn is open is stale and goes nowhere', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.result());
  // The operator sent the next message before Claude Code's guess arrived.
  assert.equal(runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'next' }), null);
  await settle();
  assert.equal(ofType(runner.events, 'turn.started').length, 2);
  await runner.fake.push(suggestion('Run the tests'));
  assert.deepEqual(payloads(runner.events, 'suggestion.updated'), []);
});

test('a long suggestion is cut to its most characters, never inside a character', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.result());
  await runner.fake.push(suggestion('🐦'.repeat(MAX_SUGGESTION_CHARS + 10)));
  assertValid(runner.events);
  const [p] = payloads(runner.events, 'suggestion.updated');
  assert.equal(Array.from(p.text).length, MAX_SUGGESTION_CHARS);
  assert.equal(p.text, '🐦'.repeat(MAX_SUGGESTION_CHARS));
});
