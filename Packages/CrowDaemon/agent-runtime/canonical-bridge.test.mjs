// node --test — the canonical bridge (crow#1617): commands, approvals and
// questions, steering and queueing, interrupt escalation, the stall watchdog,
// usage, hooks and the query options. A fake query and a fake clock.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  CANCEL_MESSAGE, DECLINE_MESSAGE, HOOK_EVENTS, INTERRUPT_TIMEOUT_MS, MAX_IMAGE_BASE64_BYTES, STOP_TASK_TIMEOUT_MS,
  attachmentContent,
  createCanonicalBridge, modelCatalog, parseMessageContent, permissionResultFromDecision, sessionFlagProblem,
  sessionPermissionUpdates, sidecarOptions, sniffImageType,
} from './bridge.mjs';
import { STALL_MS } from './runtime-events.mjs';
import {
  CONV, SESSION_ID, createRunner, fakeClock, fixtureImage, ofType, payloads, schemaErrors, sdk, settle, startTurn, uuid,
} from './fixtures/harness.mjs';

function assertValid(events) {
  for (const e of events) {
    const errors = schemaErrors(e);
    assert.equal(errors, null, `${e.type} fails schema.json: ${JSON.stringify(errors)}\n${JSON.stringify(e)}`);
  }
}

const signal = () => new AbortController().signal;

function ask(runner, toolName, input, options = {}) {
  return runner.fake.state.options.canUseTool(toolName, input, { signal: signal(), toolUseID: 'toolu_1', requestId: 'r1', ...options });
}

test('an approval carries the reason, the blocked path and the full input, and waits for respond', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const input = { file_path: '/etc/hosts', content: 'x'.repeat(2000) };
  const answer = ask(runner, 'Write', input, {
    decisionReason: 'Outside the working directory', blockedPath: '/etc/hosts',
    suggestions: [{ type: 'addDirectories', directories: ['/etc'], destination: 'session' }],
  });
  const [req] = payloads(runner.events, 'request.opened');
  assert.deepEqual({ ...req, created_at: undefined }, {
    request_id: 'request:claude:toolu_1', item_id: 'item:claude:toolu_1', turn_id: `turn:claude:${uuid(1)}`,
    kind: 'file_change', status: 'pending', response_capability: { type: 'live', supports_feedback: true },
    created_at: undefined, tool_name: 'Write', reason: 'Outside the working directory', blocked_path: '/etc/hosts',
    offered_decisions: ['accept', 'accept_for_session', 'decline', 'cancel'],
  });
  const item = payloads(runner.events, 'item.upserted').find((p) => p.item_id === 'item:claude:toolu_1');
  assert.deepEqual([item.status, item.input], ['waiting', input]);
  assert.equal(runner.bridge.pendingCount, 1);
  assert.equal(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'accept' }), null);
  assert.deepEqual(await answer, { behavior: 'allow', updatedInput: input, toolUseID: 'toolu_1', decisionClassification: 'user_temporary' });
  assert.equal(runner.bridge.pendingCount, 0);
  // Exactly once: a second answer finds nothing.
  assert.match(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'accept' }), /no pending request/);
  const [resolved] = payloads(runner.events, 'request.resolved');
  assert.deepEqual([resolved.status, resolved.decision], ['resolved', 'accept']);
  assert.ok(resolved.resolved_at);
  assertValid(runner.events);
});

test('decisions map onto the SDK\'s permission results', () => {
  const base = { toolName: 'Bash', input: { command: 'ls' }, toolUseID: 't' };
  const suggestions = [
    { type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'ls:*' }], behavior: 'allow', destination: 'localSettings' },
    { type: 'addDirectories', directories: ['/tmp'], destination: 'userSettings' },
  ];
  assert.deepEqual(permissionResultFromDecision({ ...base, decision: 'accept_for_session', suggestions }), {
    behavior: 'allow', updatedInput: { command: 'ls' }, toolUseID: 't', decisionClassification: 'user_permanent',
    updatedPermissions: [{ ...suggestions[0], destination: 'session' }, { ...suggestions[1], destination: 'session' }],
  });
  // Nothing suggested: nothing to keep, never a rule for the whole tool.
  for (const none of [undefined, [], [null, 'Bash']]) assert.deepEqual(sessionPermissionUpdates(none), []);
  assert.deepEqual(permissionResultFromDecision({ ...base, decision: 'accept_for_session', suggestions: [] }), {
    behavior: 'allow', updatedInput: { command: 'ls' }, toolUseID: 't', decisionClassification: 'user_temporary',
  });
  assert.deepEqual(permissionResultFromDecision({ ...base, decision: 'decline', feedback: '  use git status  ' }), {
    behavior: 'deny', message: 'The user declined this tool call and said:\nuse git status', toolUseID: 't', decisionClassification: 'user_reject',
  });
  assert.equal(DECLINE_MESSAGE, 'User declined tool execution.');
  assert.equal(CANCEL_MESSAGE, 'User cancelled tool execution.');
  assert.deepEqual(permissionResultFromDecision({ ...base, decision: 'decline' }), {
    behavior: 'deny', message: 'User declined tool execution.', toolUseID: 't', decisionClassification: 'user_reject',
  });
  // Blank feedback is no feedback.
  assert.equal(permissionResultFromDecision({ ...base, decision: 'decline', feedback: '  \n ' }).message, 'User declined tool execution.');
  assert.deepEqual(permissionResultFromDecision({ ...base, decision: 'cancel' }), {
    behavior: 'deny', message: 'User cancelled tool execution.', toolUseID: 't', decisionClassification: 'user_reject', interrupt: true,
  });
  // A cancel ends the turn: feedback never rides with it.
  assert.equal(permissionResultFromDecision({ ...base, decision: 'cancel', feedback: 'why' }).message, 'User cancelled tool execution.');
  // ExitPlanMode is an ordinary approval; accepting it applies Claude's own suggestions (its setMode).
  const plan = [{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }];
  assert.deepEqual(permissionResultFromDecision({ ...base, toolName: 'ExitPlanMode', input: { plan: '1. do it' }, decision: 'accept', suggestions: plan }).updatedPermissions, plan);
  assert.equal('updatedPermissions' in permissionResultFromDecision({ ...base, decision: 'accept', suggestions }), false);
});

test('decline with feedback, cancel and the camelCase alias go through respond', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const first = ask(runner, 'Bash', { command: 'rm -rf /' }, { toolUseID: 'a' });
  // An unknown decision is refused, naming the ones it takes, and the request stays open.
  assert.equal(runner.bridge.handle({ op: 'respond', request_id: 'request:claude:a', decision: 'maybe' }),
    'decision must be one of accept, accept_for_session, decline, cancel (got "maybe")');
  assert.match(runner.bridge.handle({ op: 'respond', request_id: 'request:claude:a', decision: 'allow' }), /decision must be one of/);
  assert.equal(runner.bridge.pendingCount, 1);
  runner.bridge.handle({ op: 'respond', request_id: 'request:claude:a', decision: 'decline', feedback: 'not that' });
  assert.equal((await first).message, 'The user declined this tool call and said:\nnot that');
  const make = { type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'make:*' }], behavior: 'allow', destination: 'localSettings' };
  const second = ask(runner, 'Bash', { command: 'make' }, { toolUseID: 'b', suggestions: [make] });
  runner.bridge.handle({ op: 'respond', request_id: 'request:claude:b', decision: 'acceptForSession' });
  assert.deepEqual((await second).updatedPermissions, [{ ...make, destination: 'session' }]);
  const third = ask(runner, 'Bash', { command: 'sleep 9' }, { toolUseID: 'c' });
  runner.bridge.handle({ op: 'respond', request_id: 'request:claude:c', decision: 'cancel' });
  assert.deepEqual(await third, {
    behavior: 'deny', message: 'User cancelled tool execution.', toolUseID: 'c', decisionClassification: 'user_reject', interrupt: true,
  });
  const resolved = payloads(runner.events, 'request.resolved');
  assert.deepEqual(resolved.map((r) => [r.decision, r.feedback]), [['decline', 'not that'], ['accept_for_session', undefined], ['cancel', undefined]]);
  // A declined call's error result is a cancelled row, not a failure.
  await runner.fake.push(sdk.assistant('m', [sdk.toolUse('a', 'Bash', { command: 'rm -rf /' })]));
  await runner.fake.push(sdk.toolResult('a', 'The user declined this tool call and said:\nnot that', { is_error: true }));
  assert.equal(payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:a').at(-1).status, 'cancelled');
  assertValid(runner.events);
});

test('Always allow is offered only with something Claude suggested, and never where Claude asked not to offer it', async () => {
  const scoped = [{ type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'make:*' }], behavior: 'allow', destination: 'localSettings' }];
  const cases = [
    ['suggested', { suggestions: scoped }, true],
    ['suppressed', { suggestions: scoped, suppressAlwaysAllowRule: true }, false],
    ['no suggestions', {}, false],
    ['an empty list', { suggestions: [] }, false],
    ['nothing usable', { suggestions: [null, 'Bash'] }, false],
  ];
  for (const [label, options, offered] of cases) {
    const runner = createRunner();
    await startTurn(runner);
    const answer = ask(runner, 'Bash', { command: 'make' }, options);
    const [req] = payloads(runner.events, 'request.opened');
    assert.deepEqual(req.offered_decisions,
      offered ? ['accept', 'accept_for_session', 'decline', 'cancel'] : ['accept', 'decline', 'cancel'], label);
    if (offered) {
      assert.equal(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'accept_for_session' }), null);
      assert.deepEqual((await answer).updatedPermissions, [{ ...scoped[0], destination: 'session' }]);
    } else {
      // Refused, and the request stays open for an answer it does offer.
      assert.match(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'accept_for_session' }), /not offered/, label);
      assert.equal(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'accept' }), null);
      const result = await answer;
      assert.deepEqual([result.behavior, result.decisionClassification, 'updatedPermissions' in result], ['allow', 'user_temporary', false], label);
    }
    assertValid(runner.events);
  }
});

test('questions are answered as data and validated', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const input = {
    questions: [
      { question: 'Which color?', header: 'Color', multiSelect: false, options: [{ label: 'Red', description: 'warm' }, { label: 'Blue' }] },
      { question: 'Which sizes?', header: 'Size', multiSelect: true, options: [{ label: 'S' }, { label: 'M' }, { label: 'L' }] },
    ],
  };
  const answer = ask(runner, 'AskUserQuestion', input);
  const [req] = payloads(runner.events, 'request.opened');
  assert.equal(req.kind, 'user_input');
  assert.deepEqual(req.response_capability, { type: 'live', supports_feedback: false });
  assert.equal('offered_decisions' in req, false);
  assert.deepEqual(req.questions, [
    { id: 'q1', header: 'Color', question: 'Which color?', multi_select: false, options: [{ label: 'Red', description: 'warm' }, { label: 'Blue' }] },
    { id: 'q2', header: 'Size', question: 'Which sizes?', multi_select: true, options: [{ label: 'S' }, { label: 'M' }, { label: 'L' }] },
  ]);
  assert.match(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'accept', answers: { q1: ['Red'] } }), /unanswered: Which sizes\?/);
  assert.match(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'accept', answers: [] }), /answers must be an object/);
  assert.equal(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'accept',
    answers: { q1: ['Red'], q2: ['S', 'L'] } }), null);
  assert.deepEqual(await answer, {
    behavior: 'allow', toolUseID: 'toolu_1',
    updatedInput: { ...input, answers: { 'Which color?': 'Red', 'Which sizes?': 'S, L' } },
  });
  const [resolved] = payloads(runner.events, 'request.resolved');
  assert.deepEqual(resolved.answers, { q1: ['Red'], q2: ['S', 'L'] });
  assertValid(runner.events);
});

test('every request settles once: by abort, and by the query ending', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const controller = new AbortController();
  const aborted = ask(runner, 'Bash', { command: 'a' }, { toolUseID: 'a', signal: controller.signal });
  const open = ask(runner, 'Bash', { command: 'b' }, { toolUseID: 'b' });
  controller.abort();
  // An abort is a cancel: the same answer as the operator's Cancel.
  assert.deepEqual(await aborted, {
    behavior: 'deny', message: 'User cancelled tool execution.', toolUseID: 'a', decisionClassification: 'user_reject', interrupt: true,
  });
  assert.match(runner.bridge.handle({ op: 'respond', request_id: 'request:claude:a', decision: 'accept' }), /no pending request/);
  await runner.fake.end();
  await settle();
  assert.equal((await open).behavior, 'deny');
  const resolved = payloads(runner.events, 'request.resolved');
  assert.deepEqual(resolved.map((r) => [r.request_id, r.status, r.decision]),
    [['request:claude:a', 'cancelled', 'cancel'], ['request:claude:b', 'cancelled', undefined]]);
  assert.equal(runner.bridge.pendingCount, 0);
  // The stream ended mid-turn: a transport failure, with the open row cut off.
  const [done] = payloads(runner.events, 'turn.completed');
  assert.deepEqual([done.status, done.failure.class], ['failed', 'transport_error']);
  assert.equal(payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:b').at(-1).status, 'interrupted');
  assertValid(runner.events);
});

test('a turn closing does not settle its open requests: Claude Code withdraws them, and the abort settles them once', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const controller = new AbortController();
  const open = ask(runner, 'Bash', { command: 'make' }, { toolUseID: 'late', signal: controller.signal });
  let answered = null;
  open.then((r) => { answered = r; });
  runner.bridge.handle({ op: 'interrupt' });
  await settle();
  await runner.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true, terminal_reason: 'aborted_tools' }));
  assert.equal(payloads(runner.events, 'turn.completed')[0].status, 'interrupted');
  assert.equal(ofType(runner.events, 'request.resolved').length, 0);
  assert.equal(answered, null);
  // The CLI's control_cancel_request for the prompt: the SDK aborts canUseTool's signal.
  controller.abort();
  const result = await open;
  assert.equal(result.behavior, 'deny');
  const resolved = payloads(runner.events, 'request.resolved');
  assert.deepEqual(resolved.map((r) => [r.request_id, r.status]), [['request:claude:late', 'cancelled']]);
  assert.equal(runner.bridge.pendingCount, 0);
  assertValid(runner.events);
});

/** A runner whose turn launched a background subagent (the default: no run_in_background) that asks to run Bash. */
async function backgroundAsk(runner) {
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_bg', 'Agent', { description: 'audit', prompt: 'p', subagent_type: 'general-purpose' })]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', tool_use_id: 'toolu_bg', description: 'audit' }));
  await runner.fake.push(sdk.toolResult('toolu_bg', 'Async agent launched successfully.',
    { tool_use_result: { status: 'async_launched', isAsync: true, agentId: 'agent-bg', description: 'audit', prompt: 'p' } }));
  await runner.fake.push(sdk.assistant('c1', [sdk.toolUse('toolu_child', 'Bash', { command: 'git log -1' })], 'toolu_bg', { agent_id: 'agent-bg' }));
  const answer = ask(runner, 'Bash', { command: 'git log -1' }, { toolUseID: 'toolu_child', agentID: 'agent-bg' });
  await runner.fake.push(sdk.assistant('m2', [{ type: 'text', text: 'The audit runs in the background.' }]));
  await runner.fake.push(sdk.result());
  return { answer }; // not the promise itself: an async function would wait for it
}

test('a subagent\'s approval lands in its thread even when it comes before any of the subagent\'s frames is read', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_ag', 'Agent', { description: 'audit', prompt: 'p', subagent_type: 'general-purpose' })]));
  // A shell task's id is no agent's: it maps nothing.
  await runner.fake.push(sdk.system('task_started', { task_id: 'shell-1', tool_use_id: 'toolu_ag', description: 'x', task_type: 'local_bash' }));
  // The subagent's task_id is its agent_id.
  await runner.fake.push(sdk.system('task_started', { task_id: 'agent-early', tool_use_id: 'toolu_ag', description: 'audit', task_type: 'local_agent' }));
  // canUseTool runs ahead of the frames still in the SDK's queue.
  ask(runner, 'Bash', { command: 'git status' }, { toolUseID: 'toolu_early', agentID: 'agent-early' });
  ask(runner, 'Bash', { command: 'ls' }, { toolUseID: 'toolu_shell', agentID: 'shell-1' });
  const rows = new Map(payloads(runner.events, 'item.upserted').map((p) => [p.item_id, p]));
  const early = rows.get('item:claude:toolu_early');
  assert.deepEqual([early.parent_item_id, early.turn_id], ['item:claude:toolu_ag', `turn:claude:${first}`]);
  assert.equal(rows.get('item:claude:toolu_shell').parent_item_id, undefined);
  const req = payloads(runner.events, 'request.opened').find((r) => r.item_id === 'item:claude:toolu_early');
  assert.equal(req.turn_id, `turn:claude:${first}`);
  assert.equal(payloads(runner.events, 'turn.started').length, 1, 'no turn opened for it');
  // Its frames then arrive and land on the same row.
  await runner.fake.push(sdk.assistant('c1', [sdk.toolUse('toolu_early', 'Bash', { command: 'git status' })], 'toolu_ag', { agent_id: 'agent-early' }));
  const after = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:toolu_early').at(-1);
  assert.equal(after.parent_item_id, 'item:claude:toolu_ag');
  assertValid(runner.events);
});

test('a background subagent\'s request stays answerable after the turn that launched it completes', async () => {
  const runner = createRunner();
  const { answer } = await backgroundAsk(runner);
  assert.equal(payloads(runner.events, 'turn.completed')[0].status, 'completed');
  assert.equal(ofType(runner.events, 'request.resolved').length, 0);
  const latest = (id) => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${id}`).at(-1);
  assert.equal(latest('toolu_bg').status, 'running');
  assert.deepEqual([latest('toolu_child').status, latest('toolu_child').parent_item_id], ['waiting', 'item:claude:toolu_bg']);
  assert.equal(payloads(runner.events, 'request.opened')[0].turn_id, `turn:claude:${uuid(1)}`);
  // The operator answers after the turn ended.
  assert.equal(runner.bridge.handle({ op: 'respond', request_id: 'request:claude:toolu_child', decision: 'accept' }), null);
  assert.equal((await answer).behavior, 'allow');
  assert.equal(latest('toolu_child').status, 'running');
  await runner.fake.push(sdk.toolResult('toolu_child', 'abc123 Fix it', {}, 'toolu_bg'));
  await runner.fake.push(sdk.system('task_notification', { task_id: 'k1', tool_use_id: 'toolu_bg', status: 'completed', summary: 'clean', output_file: '' }));
  assert.deepEqual([latest('toolu_child').status, latest('toolu_bg').status], ['completed', 'completed']);
  assertValid(runner.events);
});

test('a background subagent outlives a failed turn too, and ends with the query', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_bg', 'Agent', { description: 'audit', prompt: 'p' })]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', tool_use_id: 'toolu_bg' }));
  await runner.fake.push(sdk.toolResult('toolu_bg', 'Async agent launched successfully.', { tool_use_result: { status: 'async_launched', agentId: 'a' } }));
  await runner.fake.push(sdk.start('c1', null, 'toolu_bg'));
  await runner.fake.push(sdk.blockStart(0, 'text', 'toolu_bg'));
  await runner.fake.push(sdk.delta(0, 'still reading', 'toolu_bg'));
  await runner.fake.push(sdk.result({ is_error: true, api_error_status: 500, result: 'API Error: 500' }));
  const latest = (id) => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === id).at(-1);
  assert.equal(payloads(runner.events, 'turn.completed')[0].status, 'failed');
  assert.equal(latest('item:claude:toolu_bg').status, 'running');
  // Its streaming text was not closed with the turn (a streamed item's first snapshot is its last).
  assert.equal(latest('item:claude:c1#0'), undefined);
  // The subagent keeps streaming after the turn, and the stream's text still arrives.
  await runner.fake.push(sdk.delta(0, ' the logs', 'toolu_bg'));
  await runner.fake.end();
  await settle();
  assert.deepEqual([latest('item:claude:toolu_bg').status, latest('item:claude:c1#0').status], ['interrupted', 'interrupted']);
  const text = payloads(runner.events, 'item.delta').filter((d) => d.item_id === 'item:claude:c1#0').map((d) => d.text).join('');
  assert.equal(text, 'still reading the logs');
  assert.deepEqual(runner.bridge.translator.held, { items: 0, requests: 0, streams: 0 });
  assertValid(runner.events);
});

test('live tasks outlive a failed turn, end as interrupted with their query, and the next query starts with none (crow#1695)', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [
    sdk.toolUse('toolu_cmd', 'Bash', { command: 'make parity', description: 'Run the parity gates', run_in_background: true }),
    sdk.toolUse('toolu_agent', 'Agent', { description: 'Survey PRs', prompt: 'p', run_in_background: true }),
  ]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'b1', tool_use_id: 'toolu_cmd', task_type: 'local_bash', description: 'Run the parity gates', is_backgrounded: true }));
  await runner.fake.push(sdk.toolResult('toolu_cmd', 'Command running in background with ID: b1.', { tool_use_result: { backgroundTaskId: 'b1' } }));
  await runner.fake.push(sdk.system('task_started', { task_id: 'a1', tool_use_id: 'toolu_agent', task_type: 'local_agent', description: 'Survey PRs', is_backgrounded: true }));
  await runner.fake.push(sdk.toolResult('toolu_agent', 'Async agent launched successfully.', { tool_use_result: { status: 'async_launched', agentId: 'a1' } }));
  await runner.fake.push(sdk.result({ is_error: true, api_error_status: 500, result: 'API Error: 500' }));
  const latestTask = (id) => payloads(runner.events, 'task.updated').filter((p) => p.task_id === id).at(-1);
  const latestItem = (id) => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${id}`).at(-1);
  assert.equal(payloads(runner.events, 'turn.completed')[0].status, 'failed');
  assert.deepEqual([latestItem('toolu_cmd').status, latestItem('toolu_agent').status], ['running', 'running']);
  assert.deepEqual(runner.bridge.translator.liveTasks.map((t) => [t.task_id, t.kind]), [['b1', 'shell'], ['a1', 'subagent']]);
  // The Claude Code process that ran them is gone: they end with it.
  await runner.fake.end();
  await settle();
  for (const id of ['b1', 'a1']) {
    const task = latestTask(id);
    assert.equal(task.status, 'interrupted');
    assert.ok(task.ended_at);
  }
  assert.deepEqual([latestItem('toolu_cmd').status, latestItem('toolu_agent').status], ['interrupted', 'interrupted']);
  assert.deepEqual(runner.bridge.translator.liveTasks, []);
  // The next message runs a new query, which starts with no tasks; the old
  // process's notification changes nothing, and its task id may run again.
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'again' });
  await settle();
  assert.equal(runner.fake.state.calls, 2);
  await runner.fake.push(sdk.init());
  const before = payloads(runner.events, 'task.updated').length;
  await runner.fake.push(sdk.system('task_notification', { task_id: 'b1', status: 'completed', summary: 'late', output_file: '', reason: 'worker_restart' }));
  await runner.fake.push(sdk.system('task_notification', { task_id: 'gone', status: 'completed', summary: 'older', output_file: '', reason: 'worker_restart' }));
  assert.equal(payloads(runner.events, 'task.updated').length, before);
  await runner.fake.push(sdk.system('task_started', { task_id: 'b1', task_type: 'local_bash', description: 'Run the parity gates', is_backgrounded: true }));
  assert.equal(latestTask('b1').status, 'running');
  await runner.fake.push(sdk.result());
  assert.deepEqual(payloads(runner.events, 'turn.completed').map((p) => p.status), ['failed', 'completed']);
  assertValid(runner.events);
});

// --- Stopping one task (crow#1697) ---

const BACKGROUND_WORK = [
  // [task id, task type, launching call, description, its launch result]
  ['b1', 'local_bash', 'toolu_cmd', 'Sleep in background', { backgroundTaskId: 'b1' }],
  ['m1', 'local_bash', 'toolu_mon', 'tick every 30s', { taskId: 'm1', timeoutMs: 300000, persistent: false }],
  ['a1', 'local_agent', 'toolu_agent', 'sleeper', { status: 'async_launched', agentId: 'a1' }],
];

/**
 * A turn that leaves a background command, a Monitor and a background
 * subagent running, framed as Claude Code 2.1.332 frames them (the live
 * probe in crow#1697's PR): the live set, `task_started`, then the call's
 * launch result. The turn then ends.
 */
async function launchBackgroundWork(runner) {
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [
    sdk.toolUse('toolu_cmd', 'Bash', { command: 'sleep 600', description: 'Sleep in background', run_in_background: true }),
    sdk.toolUse('toolu_mon', 'Monitor', { command: 'while true; do echo tick; sleep 30; done', description: 'tick every 30s', timeout_ms: 300000 }),
    sdk.toolUse('toolu_agent', 'Agent', { description: 'sleeper', prompt: 'p', run_in_background: true }),
  ]));
  const level = [];
  for (const [id, type, toolUseId, description, launched] of BACKGROUND_WORK) {
    level.push({ task_id: id, task_type: type, description });
    await runner.fake.push(sdk.system('background_tasks_changed', { tasks: [...level] }));
    await runner.fake.push(sdk.system('task_started', { task_id: id, tool_use_id: toolUseId, task_type: type, description, is_backgrounded: true }));
    await runner.fake.push(sdk.toolResult(toolUseId, 'launched', { tool_use_result: launched }));
  }
  await runner.fake.push(sdk.result());
}

/** What Claude Code sends once it stopped a task: a `killed` patch, a `stopped` notification, then the live set without it. */
async function taskStopped(runner, taskId, stillRunning) {
  const [, , toolUseId, description] = BACKGROUND_WORK.find(([id]) => id === taskId);
  await runner.fake.push(sdk.system('task_updated', { task_id: taskId, patch: { status: 'killed', end_time: 1796932394923 } }));
  await runner.fake.push(sdk.system('task_notification', { task_id: taskId, tool_use_id: toolUseId, status: 'stopped', summary: description, output_file: '' }));
  await runner.fake.push(sdk.system('background_tasks_changed', {
    tasks: BACKGROUND_WORK.filter(([id]) => stillRunning.includes(id)).map(([id, type]) => ({ task_id: id, task_type: type })),
  }));
}

const latestTaskOf = (runner, id) => payloads(runner.events, 'task.updated').filter((p) => p.task_id === id).at(-1);
const liveTaskIds = (runner) => runner.bridge.translator.liveTasks.map((t) => t.task_id);

test('stopTask stops a background command, a Monitor and a subagent one at a time, and the session goes on (crow#1697)', async () => {
  const runner = createRunner();
  await launchBackgroundWork(runner);
  assert.deepEqual(runner.bridge.translator.liveTasks.map((t) => [t.task_id, t.kind]), [['b1', 'shell'], ['m1', 'monitor'], ['a1', 'subagent']]);

  const stopping = runner.bridge.stopTask('b1');
  let answer = null;
  stopping.then((r) => { answer = r; });
  await settle();
  assert.deepEqual(runner.fake.state.stops, ['b1']);
  // Claude Code has answered, but the task hasn't ended yet: the stop waits.
  assert.equal(answer, null);
  await taskStopped(runner, 'b1', ['m1', 'a1']);
  assert.deepEqual(await stopping, { task_id: 'b1', stopped: true, status: 'stopped' });
  assert.equal(latestTaskOf(runner, 'b1').status, 'stopped');
  // The command's call ends with its task.
  const call = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:toolu_cmd').at(-1);
  assert.equal(call.status, 'interrupted');
  assert.deepEqual(liveTaskIds(runner), ['m1', 'a1']);

  const monitor = runner.bridge.stopTask('m1');
  await settle();
  await taskStopped(runner, 'm1', ['a1']);
  assert.deepEqual(await monitor, { task_id: 'm1', stopped: true, status: 'stopped' });

  const subagent = runner.bridge.stopTask('a1');
  await settle();
  await taskStopped(runner, 'a1', []);
  assert.deepEqual(await subagent, { task_id: 'a1', stopped: true, status: 'stopped' });
  assert.deepEqual(runner.fake.state.stops, ['b1', 'm1', 'a1']);
  assert.deepEqual(liveTaskIds(runner), []);

  // Nothing else stopped: no interrupt, no close, and the next message runs on the same query.
  assert.equal(runner.fake.state.interrupts, 0);
  assert.equal(runner.fake.state.closed, false);
  assert.equal(runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'still there?' }), null);
  await settle();
  assert.equal(runner.fake.state.calls, 1);
  assert.equal(runner.fake.state.prompts.length, 2);
  assertValid(runner.events);
});

test('stopTask: an unknown or ended task never reaches Claude Code, no end in 5 s is a timeout, and an end of another kind says so (crow#1697)', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await launchBackgroundWork(runner);
  // Claude Code answers a stop of these as if it had stopped something: the bridge answers them itself.
  for (const id of ['bzzzzzzzz', '', undefined]) {
    assert.deepEqual(await runner.bridge.stopTask(id), { task_id: id, stopped: false, reason: 'unknown_task' });
  }
  await runner.fake.push(sdk.system('task_notification', { task_id: 'b1', tool_use_id: 'toolu_cmd', status: 'completed', summary: 'exit 0', output_file: '' }));
  assert.deepEqual(await runner.bridge.stopTask('b1'), { task_id: 'b1', stopped: false, reason: 'not_running', status: 'completed' });
  assert.deepEqual(runner.fake.state.stops, []);

  // No end within the wait.
  let answer = null;
  const silent = runner.bridge.stopTask('m1');
  silent.then((r) => { answer = r; });
  await settle();
  clock.advance(STOP_TASK_TIMEOUT_MS - 1);
  await settle();
  assert.equal(answer, null);
  clock.advance(1);
  assert.deepEqual(await silent, { task_id: 'm1', stopped: false, reason: 'timeout' });
  assert.equal(latestTaskOf(runner, 'm1').status, 'running');

  // Claude Code's patch says it killed the task but its notification is late:
  // stopped, as the translator records it once the grace runs out.
  const patched = runner.bridge.stopTask('m1');
  await settle();
  await runner.fake.push(sdk.system('task_updated', { task_id: 'm1', patch: { status: 'killed' } }));
  clock.advance(STOP_TASK_TIMEOUT_MS);
  assert.deepEqual(await patched, { task_id: 'm1', stopped: true, status: 'stopped' });
  assert.equal(latestTaskOf(runner, 'm1').status, 'stopped');

  // The task finished on its own before the stop reached it.
  const racing = runner.bridge.stopTask('a1');
  await settle();
  await runner.fake.push(sdk.system('task_notification', { task_id: 'a1', tool_use_id: 'toolu_agent', status: 'completed', summary: 'done', output_file: '' }));
  assert.deepEqual(await racing, { task_id: 'a1', stopped: false, reason: 'not_running', status: 'completed' });
  assert.deepEqual(runner.fake.state.stops, ['m1', 'm1', 'a1']);
  assert.equal(clock.pendingTimers, 0, 'no stop leaves a timer behind');
  assertValid(runner.events);
});

test('stopTask: a task type Claude Code has no stop for is unsupported, another refusal fails, and so does an SDK without stopTask (crow#1697)', async () => {
  const cases = [
    ['a task type with no stop', (s) => { s.onStopTask = () => { throw new Error('StopTask: Unsupported task type: dream'); }; },
      { reason: 'unsupported', error: 'StopTask: Unsupported task type: dream' }],
    ['a refusal', (s) => { s.onStopTask = () => { throw new Error('stop_task is not supported in this context (callback not registered)'); }; },
      { reason: 'failed', error: 'stop_task is not supported in this context (callback not registered)' }],
    ['no stopTask', (s) => { s.noStopTask = true; }, { reason: 'unsupported', error: "this Agent SDK can't stop a task" }],
  ];
  for (const [label, arrange, expected] of cases) {
    const runner = createRunner();
    arrange(runner.fake.state);
    await launchBackgroundWork(runner);
    assert.deepEqual(await runner.bridge.stopTask('b1'), { task_id: 'b1', stopped: false, ...expected }, label);
    assert.equal(latestTaskOf(runner, 'b1').status, 'running', label);
  }
});

test('stopAllTasks stops each live task but housekeeping, each with its own stop, and never restarts Claude Code (crow#1697)', async () => {
  const runner = createRunner();
  await launchBackgroundWork(runner);
  await runner.fake.push(sdk.system('task_started', { task_id: 'd1', task_type: 'dream', description: 'Consolidating memory', ambient: true }));
  assert.deepEqual(liveTaskIds(runner), ['b1', 'm1', 'a1', 'd1']);
  const all = runner.bridge.stopAllTasks();
  await settle();
  assert.deepEqual(runner.fake.state.stops, ['b1', 'm1', 'a1']);
  await taskStopped(runner, 'b1', ['m1', 'a1']);
  await taskStopped(runner, 'a1', ['m1']);
  await taskStopped(runner, 'm1', []);
  assert.deepEqual(await all, ['b1', 'm1', 'a1'].map((id) => ({ task_id: id, stopped: true, status: 'stopped' })));
  assert.deepEqual(liveTaskIds(runner), ['d1']);
  assert.deepEqual([runner.fake.state.interrupts, runner.fake.state.closed, runner.fake.state.calls], [0, false, 1]);
  // Only housekeeping left: nothing to stop.
  assert.deepEqual(await runner.bridge.stopAllTasks(), []);
  assert.deepEqual(runner.fake.state.stops, ['b1', 'm1', 'a1']);
  assertValid(runner.events);
});

/**
 * One turn that launches a subagent which runs Bash (asked and approved),
 * reads a 64 KiB result and answers. In the background, the launching turn
 * closes first and the subagent works on after it.
 */
async function agentCycle(runner, n, { background }) {
  const task = `toolu_agent_${n}`;
  const child = `toolu_bash_${n}`;
  const agentId = `agent-${n}`;
  await startTurn(runner, { id: uuid(100 + n), content: `audit ${n}` });
  const input = { description: 'audit', prompt: 'p', ...(background ? {} : { run_in_background: false }) };
  await runner.fake.push(sdk.assistant(`m${n}`, [sdk.toolUse(task, 'Agent', input)]));
  await runner.fake.push(sdk.system('task_started', { task_id: `k${n}`, tool_use_id: task }));
  const subagent = async () => {
    await runner.fake.push(sdk.assistant(`c${n}`, [sdk.toolUse(child, 'Bash', { command: 'cat big.log' })], task, { agent_id: agentId }));
    const answer = ask(runner, 'Bash', { command: 'cat big.log' }, { toolUseID: child, agentID: agentId });
    assert.equal(runner.bridge.handle({ op: 'respond', request_id: `request:claude:${child}`, decision: 'accept' }), null);
    assert.equal((await answer).behavior, 'allow');
    await runner.fake.push(sdk.toolResult(child, 'x'.repeat(64 * 1024), {}, task));
    // Its answer streams, so its thread has a stream of its own.
    await runner.fake.push(sdk.start(`d${n}`, null, task));
    await runner.fake.push(sdk.blockStart(0, 'text', task));
    await runner.fake.push(sdk.delta(0, 'Nothing odd in the log.', task));
    await runner.fake.push(sdk.stop(0, task));
    await runner.fake.push(sdk.assistant(`d${n}`, [{ type: 'text', text: 'Nothing odd in the log.' }], task, { agent_id: agentId }));
    await runner.fake.push(sdk.system('task_notification', { task_id: `k${n}`, tool_use_id: task, status: 'completed', summary: 'clean', output_file: '' }));
  };
  if (background) {
    await runner.fake.push(sdk.toolResult(task, 'Async agent launched successfully.', { tool_use_result: { status: 'async_launched', agentId } }));
    await runner.fake.push(sdk.assistant(`e${n}`, [{ type: 'text', text: 'The audit runs in the background.' }]));
    await runner.fake.push(sdk.result());
    await subagent();
  } else {
    await subagent();
    await runner.fake.push(sdk.toolResult(task, [{ type: 'text', text: 'clean' }], { tool_use_result: { status: 'completed', agentId, content: [] } }));
    await runner.fake.push(sdk.result());
  }
}

test('a background subagent is forgotten when it ends, as a foreground one is when its turn closes', async () => {
  const held = {};
  for (const background of [false, true]) {
    const runner = createRunner();
    await agentCycle(runner, 1, { background });
    assertValid(runner.events);
    const after = { ...runner.bridge.translator.held };
    for (let n = 2; n <= 40; n++) {
      runner.events.length = 0;
      await agentCycle(runner, n, { background });
    }
    assert.deepEqual(runner.bridge.translator.held, after, `${background ? 'background' : 'foreground'}: nothing piles up`);
    held[background ? 'background' : 'foreground'] = after;
  }
  assert.deepEqual(held.background, held.foreground);
  assert.deepEqual(held.background, { items: 0, requests: 0, streams: 0 });
});

test('a background subagent\'s declined tool is cancelled, declined before or after its launching turn closes', async () => {
  for (const declineFirst of [true, false]) {
    const runner = createRunner();
    await startTurn(runner);
    await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_bg', 'Agent', { description: 'audit', prompt: 'p' })]));
    await runner.fake.push(sdk.system('task_started', { task_id: 'k1', tool_use_id: 'toolu_bg' }));
    await runner.fake.push(sdk.toolResult('toolu_bg', 'Async agent launched successfully.', { tool_use_result: { status: 'async_launched', agentId: 'a' } }));
    await runner.fake.push(sdk.assistant('c1', [sdk.toolUse('toolu_child', 'Bash', { command: 'rm -rf build' })], 'toolu_bg', { agent_id: 'a' }));
    const answer = ask(runner, 'Bash', { command: 'rm -rf build' }, { toolUseID: 'toolu_child', agentID: 'a' });
    const decline = async () => {
      assert.equal(runner.bridge.handle({ op: 'respond', request_id: 'request:claude:toolu_child', decision: 'decline' }), null);
      assert.equal((await answer).behavior, 'deny');
    };
    if (declineFirst) await decline();
    await runner.fake.push(sdk.result());
    // A later turn is open when the declined tool's result comes back.
    await startTurn(runner, { id: uuid(2), content: 'meanwhile' });
    if (!declineFirst) await decline();
    await runner.fake.push(sdk.toolResult('toolu_child', 'The user declined.', { is_error: true }, 'toolu_bg'));
    const latest = (id) => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${id}`).at(-1);
    assert.equal(latest('toolu_child').status, 'cancelled', declineFirst ? 'declined in the launching turn' : 'declined in a later turn');
    await runner.fake.push(sdk.system('task_notification', { task_id: 'k1', tool_use_id: 'toolu_bg', status: 'completed', summary: 'done', output_file: '' }));
    assert.equal(latest('toolu_bg').status, 'completed');
    await runner.fake.push(sdk.result());
    assert.deepEqual(runner.bridge.translator.held, { items: 0, requests: 0, streams: 0 });
    assertValid(runner.events);
  }
});

test('a background subagent that stops mid-stream finishes its thread, and is forgotten', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_bg', 'Agent', { description: 'audit', prompt: 'p' })]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', tool_use_id: 'toolu_bg' }));
  await runner.fake.push(sdk.toolResult('toolu_bg', 'Async agent launched successfully.', { tool_use_result: { status: 'async_launched', agentId: 'a' } }));
  await runner.fake.push(sdk.result());
  await runner.fake.push(sdk.start('c1', null, 'toolu_bg'));
  await runner.fake.push(sdk.blockStart(0, 'text', 'toolu_bg'));
  await runner.fake.push(sdk.delta(0, 'half a sentence', 'toolu_bg'));
  await runner.fake.push(sdk.assistant('c2', [sdk.toolUse('toolu_grep', 'Grep', { pattern: 'x' })], 'toolu_bg', { agent_id: 'a' }));
  await runner.fake.push(sdk.system('task_notification', { task_id: 'k1', tool_use_id: 'toolu_bg', status: 'stopped', summary: '', output_file: '' }));
  const latest = (id) => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === id).at(-1);
  assert.deepEqual([latest('item:claude:c1#0').status, latest('item:claude:c1#0').text], ['interrupted', 'half a sentence']);
  assert.equal(latest('item:claude:toolu_grep').status, 'interrupted');
  // The buffered text goes out before the item's last snapshot.
  const deltas = payloads(runner.events, 'item.delta').filter((d) => d.item_id === 'item:claude:c1#0');
  assert.equal(deltas.map((d) => d.text).join(''), 'half a sentence');
  assert.equal(latest('item:claude:toolu_bg').status, 'interrupted');
  assert.deepEqual(runner.bridge.translator.held, { items: 0, requests: 0, streams: 0 });
  assert.equal(runner.bridge.translator.coalescingItems, 0);
  assertValid(runner.events);
});

test('a background subagent that a subagent launched runs until its own task ends (Agent SDK 0.3.353)', async () => {
  const runner = createRunner();
  await startTurn(runner);
  const latest = (id) => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${id}`).at(-1);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_outer', 'Agent', { description: 'outer', prompt: 'p', run_in_background: false })]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', tool_use_id: 'toolu_outer' }));
  await runner.fake.push(sdk.assistant('c1', [sdk.toolUse('toolu_inner', 'Agent', { description: 'inner', prompt: 'p' })], 'toolu_outer', { agent_id: 'a' }));
  await runner.fake.push(sdk.system('task_started', { task_id: 'k2', tool_use_id: 'toolu_inner' }));
  // Since 0.3.353 a nested launch's result carries `tool_use_result` too.
  await runner.fake.push(sdk.toolResult('toolu_inner', 'Async agent launched successfully.',
    { tool_use_result: { status: 'async_launched', agentId: 'b' } }, 'toolu_outer'));
  assert.equal(latest('toolu_inner').status, 'running', 'launched, not finished');
  await runner.fake.push(sdk.system('task_notification', { task_id: 'k2', tool_use_id: 'toolu_inner', status: 'completed', summary: 'found it', output_file: '' }));
  assert.equal(latest('toolu_inner').status, 'completed');
  await runner.fake.push(sdk.toolResult('toolu_outer', [{ type: 'text', text: 'done' }], { tool_use_result: { status: 'completed', agentId: 'a', content: [] } }));
  await runner.fake.push(sdk.result());
  assert.equal(latest('toolu_outer').status, 'completed');
  assert.deepEqual(runner.bridge.translator.held, { items: 0, requests: 0, streams: 0 });
  assertValid(runner.events);
});

test('an agent launched in the foreground finishes with its result', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_fg', 'Agent', { description: 'd', prompt: 'p', run_in_background: false })]));
  await runner.fake.push(sdk.system('task_started', { task_id: 'k1', tool_use_id: 'toolu_fg' }));
  await runner.fake.push(sdk.toolResult('toolu_fg', [{ type: 'text', text: 'done' }], { tool_use_result: { status: 'completed', agentId: 'a', content: [] } }));
  const row = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === 'item:claude:toolu_fg').at(-1);
  assert.deepEqual([row.status, row.output_text], ['completed', 'done']);
});

test('a query that throws fails the turn, and the next message resumes the conversation', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.fake.fail(new Error('claude exited with code 1'));
  await settle();
  const [done] = payloads(runner.events, 'turn.completed');
  assert.equal(done.failure.class, 'transport_error');
  assert.match(done.failure.message, /claude exited with code 1/);
  assert.equal(payloads(runner.events, 'notice').find((n) => n.code === 'query_error').level, 'error');
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'again' });
  await settle();
  assert.equal(runner.fake.state.calls, 2);
  assert.equal(runner.fake.state.options.resume, 'c3a1f9e2-7b4d-4e15-9a0c-2f6d8b1e4a70');
  assertValid(runner.events);
});

test('Claude Code dying before init still records the turn and its failure, with no session.started', async () => {
  const runner = createRunner();
  runner.bridge.handle({ op: 'message', command_id: uuid(1), content: 'hi' });
  await settle();
  assert.deepEqual(runner.events.map((e) => e.type), [], 'held until session.started');
  await runner.fake.fail(Object.assign(new Error('spawn claude ENOENT'), { code: 'ENOENT' }));
  await settle();
  assert.deepEqual(runner.events.map((e) => e.type), ['item.upserted', 'turn.started', 'notice', 'turn.completed']);
  assert.equal(payloads(runner.events, 'turn.completed')[0].failure.class, 'transport_error');
  assertValid(runner.events);
});

test('a resumed query\'s first turn reports no cost, not the saved conversation\'s; later turns report their own', async () => {
  // A sidecar started with --resume: Claude Code's total starts from what the transcript saved.
  const resumed = createRunner({ options: { resume: 'c3a1f9e2-7b4d-4e15-9a0c-2f6d8b1e4a70' } });
  await startTurn(resumed);
  await resumed.fake.push(sdk.result({ total_cost_usd: 4.05 })); // $4.00 saved, $0.05 this turn
  await startTurn(resumed, { id: uuid(2), content: 'next' });
  await resumed.fake.push(sdk.result({ total_cost_usd: 4.12 }));
  assert.deepEqual(payloads(resumed.events, 'turn.completed').map((p) => p.cost_usd), [undefined, 0.07]);
  assertValid(resumed.events);

  // The bridge's own restart after a failure resumes the conversation too.
  const restarted = createRunner();
  await startTurn(restarted);
  await restarted.fake.push(sdk.result({ total_cost_usd: 0.05 }));
  await startTurn(restarted, { id: uuid(2), content: 'next' });
  await restarted.fake.fail(new Error('claude exited with code 1'));
  await settle();
  await startTurn(restarted, { id: uuid(3), content: 'again' });
  assert.equal(restarted.fake.state.options.resume, 'c3a1f9e2-7b4d-4e15-9a0c-2f6d8b1e4a70');
  await restarted.fake.push(sdk.result({ total_cost_usd: 0.31 }));
  await startTurn(restarted, { id: uuid(4), content: 'and again' });
  await restarted.fake.push(sdk.result({ total_cost_usd: 0.4 }));
  assert.deepEqual(payloads(restarted.events, 'turn.completed').map((p) => [p.status, p.cost_usd]),
    [['completed', 0.05], ['failed', undefined], ['completed', undefined], ['completed', 0.09]]);
  assertValid(restarted.events);
  // A turn held for a steer spans two results: one of unknown cost makes the turn's unknown, not partial.
  const held = createRunner({ options: { resume: 'c3a1f9e2-7b4d-4e15-9a0c-2f6d8b1e4a70' } });
  const first = await startTurn(held);
  held.bridge.handle({ op: 'message', command_id: uuid(2), content: 'one more thing', mode: 'steer' });
  await settle();
  await held.fake.push(sdk.result({ user_message_uuid: first, user_message_uuids: [first], total_cost_usd: 4.05 }));
  await held.fake.push(sdk.result({ user_message_uuid: uuid(2), user_message_uuids: [uuid(2)], total_cost_usd: 4.1 }));
  const [done] = payloads(held.events, 'turn.completed');
  assert.deepEqual([done.turn_id, 'cost_usd' in done], [`turn:claude:${first}`, false]);
  assertValid(held.events);
});

test('message content: text and images become blocks; bad input starts no turn', () => {
  const png = fixtureImage(100);
  const ok = parseMessageContent([{ type: 'text', text: 'look' }, { type: 'image', source: { type: 'base64', media_type: 'image/png', data: png.base64 } }]);
  assert.deepEqual(ok.images, [{ media_type: 'image/png', byte_length: 100, sha256: png.sha256 }]);
  assert.equal(ok.text, 'look');
  assert.match(parseMessageContent([{ type: 'image', source: { type: 'base64', media_type: 'image/bmp', data: 'AAAA' } }]).error, /unsupported image type image\/bmp/);
  assert.match(parseMessageContent([{ type: 'image', source: { type: 'url', url: 'https://x' } }]).error, /base64/);
  assert.match(parseMessageContent([{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'A'.repeat(MAX_IMAGE_BASE64_BYTES + 4) } }]).error, /5 MB/);
  assert.match(parseMessageContent([{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'not base64!' } }]).error, /not base64/);
  assert.match(parseMessageContent('   ').error, /content required/);
  assert.match(parseMessageContent([{ type: 'audio' }]).error, /unsupported content block/);

  const runner = createRunner();
  assert.match(runner.bridge.handle({ op: 'message', content: 'hi' }), /command_id must be a UUID/);
  assert.match(runner.bridge.handle({ op: 'message', command_id: uuid(1), content: 'hi', mode: 'later' }), /mode must be/);
  assert.match(runner.bridge.handle({ op: 'message', command_id: uuid(1),
    content: [{ type: 'image', source: { type: 'base64', media_type: 'image/tiff', data: 'AAAA' } }] }), /unsupported image type/);
  assert.equal(runner.fake.state.calls, 0);
  assert.equal(runner.events.length, 0);
  assert.match(runner.bridge.handle({ op: 'nope' }), /unknown op/);
});

// --- Attachments (crow#1631) ---

const PNG = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
const JPEG = [0xff, 0xd8, 0xff, 0xe0];
const GIF = [...Buffer.from('GIF89a')];
const WEBP = [...Buffer.from('RIFF'), 0, 0, 0, 0, ...Buffer.from('WEBP')];

/** Files in memory: path → bytes, read through the bridge's `files` seam. */
function memFiles(map, extra = {}) {
  const bytes = (p) => {
    if (!(p in map)) { const e = new Error('no such file'); e.code = 'ENOENT'; throw e; }
    return Buffer.from(map[p]);
  };
  // The files read whole, to check a big one is only sniffed.
  const whole = [];
  return {
    readFile: (p) => { whole.push(p); return bytes(p); },
    fileSize: (p) => bytes(p).length,
    readHead: (p, n) => bytes(p).subarray(0, n),
    whole,
    ...extra,
  };
}

test('an over-limit file on disk is sniffed from its first bytes', () => {
  const dir = mkdtempSync(join(tmpdir(), 'crow-1631-'));
  try {
    const big = join(dir, 'big.png');
    const tooBig = Buffer.alloc(Math.floor(MAX_IMAGE_BASE64_BYTES * 3 / 4) + 3);
    Buffer.from(PNG).copy(tooBig);
    writeFileSync(big, tooBig);
    const small = join(dir, 'small.png');
    writeFileSync(small, Buffer.from([...PNG, 0, 0]));
    const out = attachmentContent('', [big, small]);
    assert.deepEqual(out.notes.map((n) => n.reason), ['over_image_limit']);
    assert.deepEqual(out.images.map((i) => i.name), ['small.png']);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('image types are sniffed from the bytes, never the name', () => {
  assert.equal(sniffImageType(Buffer.from([...PNG, 0])), 'image/png');
  assert.equal(sniffImageType(Buffer.from(JPEG)), 'image/jpeg');
  assert.equal(sniffImageType(Buffer.from(GIF)), 'image/gif');
  assert.equal(sniffImageType(Buffer.from(WEBP)), 'image/webp');
  assert.equal(sniffImageType(Buffer.from('%PDF-1.7')), null);
  assert.equal(sniffImageType(Buffer.from([...Buffer.from('RIFF'), 0, 0, 0, 0, ...Buffer.from('WAVE')])), null);
  assert.equal(sniffImageType(Buffer.alloc(0)), null);
});

test('an attached image becomes a base64 block with its sniffed type, and its path is listed in the text', async () => {
  // A JPEG saved as .png: the bytes decide.
  const files = memFiles({ '/a/shot.png': [...JPEG, 1, 2, 3], '/a/notes.png': [...Buffer.from('not an image')] });
  const runner = createRunner({ files });
  assert.equal(runner.bridge.handle({
    op: 'message', command_id: uuid(1), content: 'what is in these?',
    attachments: [{ path: '/a/shot.png', name: 'shot.png' }, { path: '/a/notes.png', name: 'notes.png' }],
  }), null);
  await settle();
  // Turn and item events wait for the session to start.
  await runner.fake.push(sdk.init());
  const content = runner.fake.state.prompts[0].message.content;
  assert.deepEqual(content.map((b) => b.type), ['text', 'image']);
  assert.equal(content[0].text, 'what is in these?\n\nAttached files:\n- /a/shot.png\n- /a/notes.png');
  assert.deepEqual(content[1].source, {
    type: 'base64', media_type: 'image/jpeg', data: Buffer.from([...JPEG, 1, 2, 3]).toString('base64'),
  });
  // The renamed non-image stays a path, with a notice.
  const [n] = payloads(runner.events, 'notice').filter((p) => p.code === 'attachment_as_path');
  assert.equal(n.level, 'info');
  assert.deepEqual(n.data, { path: '/a/notes.png', reason: 'not_image' });
  assert.match(n.text, /notes\.png isn't a PNG, JPEG, GIF or WebP image, so Claude gets its path only/);
  // The user item names the image, so the timeline can show it; no bytes.
  const user = payloads(runner.events, 'item.upserted').find((p) => p.kind === 'user_message');
  assert.equal(user.images.length, 1);
  assert.equal(user.images[0].name, 'shot.png');
  assert.equal(user.images[0].media_type, 'image/jpeg');
  assert.equal(JSON.stringify(runner.events).includes(content[1].source.data), false);
  assertValid(runner.events);
});

test('images over the message budget, or the 5 MB image limit, and unreadable files go as their path only', () => {
  const big = Buffer.alloc(Math.floor(MAX_IMAGE_BASE64_BYTES * 3 / 4) + 3);
  Buffer.from(PNG).copy(big);
  const files = memFiles({
    '/a/1.png': [...PNG, ...Array(60).fill(1)],
    '/a/2.png': [...PNG, ...Array(60).fill(2)],
    '/a/big.png': big,
  }, { budget: 100 });
  const out = attachmentContent('look', ['/a/1.png', '/a/2.png', '/a/big.png', '/a/gone.gif'], files);
  assert.deepEqual(out.images.map((i) => i.name), ['1.png']);
  assert.deepEqual(out.notes.map((n) => [n.name, n.reason]), [
    ['2.png', 'over_budget'], ['big.png', 'over_image_limit'], ['gone.gif', 'unreadable'],
  ]);
  assert.match(out.notes[0].text, /would take this message's images over/);
  assert.equal(files.whole.includes('/a/big.png'), false, 'an over-limit file is sniffed, not read whole');
  assert.equal(out.text, 'look\n\nAttached files:\n- /a/1.png\n- /a/2.png\n- /a/big.png\n- /a/gone.gif');
  // Text alone, or files alone.
  assert.equal(attachmentContent('', ['/a/1.png'], files).text, 'Attached files:\n- /a/1.png');
  assert.equal(attachmentContent('just text', [], files).text, 'just text');
  assert.match(attachmentContent('x', ['relative.png'], files).error, /absolute path/);
  assert.match(attachmentContent('x', 'nope', files).error, /array/);
});

test('an over-budget image stays text in the message, with a warning notice', async () => {
  const files = memFiles({ '/a/1.png': [...PNG, ...Array(60).fill(1)], '/a/2.png': [...PNG, ...Array(60).fill(2)] }, { budget: 100 });
  const runner = createRunner({ files });
  runner.bridge.handle({ op: 'message', command_id: uuid(1), content: '', attachments: ['/a/1.png', '/a/2.png'] });
  await settle();
  const content = runner.fake.state.prompts[0].message.content;
  assert.deepEqual(content.map((b) => b.type), ['text', 'image']);
  const [n] = payloads(runner.events, 'notice').filter((p) => p.code === 'attachment_as_path');
  assert.deepEqual([n.level, n.data.reason], ['warning', 'over_budget']);
  assert.match(runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'x', attachments: [7] }), /absolute path/);
  assertValid(runner.events);
});

test('the model catalog keeps each model\'s effort levels and auto mode', () => {
  assert.deepEqual(modelCatalog({ models: [
    { value: 'sonnet', displayName: 'Sonnet', description: 'd', supportsEffort: true, supportedEffortLevels: ['low', 'bogus', 'high'] },
    { value: 'x', displayName: '', description: 'd', supportsEffort: false, supportedEffortLevels: ['low'], supportsAutoMode: true },
  ] }), [
    { value: 'sonnet', display_name: 'Sonnet', description: 'd', supported_effort_levels: ['low', 'high'], supports_auto_mode: false },
    { value: 'x', display_name: 'x', description: 'd', supported_effort_levels: [], supports_auto_mode: true },
  ]);
  assert.deepEqual(modelCatalog(null), []);
});

test('initializationResult is read once per query, and again after a failed read', async () => {
  const runner = createRunner();
  runner.fake.state.initResult = new Error('not yet');
  await assert.rejects(runner.bridge.initializationResult(), /not yet/);
  runner.fake.state.initResult = { models: [{ value: 'opus', displayName: 'Opus', description: '' }] };
  assert.equal((await runner.bridge.initializationResult()).models.length, 1);
  await runner.bridge.initializationResult();
  assert.equal(runner.fake.state.initReads, 2);
  assert.equal(runner.fake.state.calls, 1, 'one query');
});

test('a steer goes with priority next, never now', async () => {
  const runner = createRunner();
  await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'and this', mode: 'steer' });
  runner.bridge.handle({ op: 'message', command_id: uuid(3), content: 'later', mode: 'queue' });
  await settle();
  const sent = runner.fake.state.prompts.slice(1).map((m) => m.priority);
  assert.deepEqual(sent, ['next', 'later']);
  assert.equal(runner.fake.state.prompts.some((m) => m.priority === 'now'), false);
});

test('a resent message is applied once', async () => {
  const runner = createRunner();
  await startTurn(runner, { id: uuid(5) });
  assert.equal(runner.bridge.handle({ op: 'message', command_id: uuid(5), content: 'hi' }), null);
  await settle();
  assert.equal(runner.fake.state.prompts.length, 1);
  assert.equal(ofType(runner.events, 'turn.started').length, 1);
});

test('a steer joins the open turn and is accepted when Claude echoes its uuid', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'also this', mode: 'steer' });
  await settle();
  const sent = runner.fake.state.prompts.at(-1);
  assert.deepEqual([sent.uuid, sent.priority], [uuid(2), 'next']);
  const steer = () => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${uuid(2)}`).at(-1);
  assert.deepEqual([steer().status, steer().delivery, steer().turn_id], ['pending', 'steer', `turn:claude:${first}`]);
  await runner.fake.push(sdk.start('m2', null, null, { user_message_uuid: uuid(2), user_message_uuids: [first, uuid(2)] }));
  assert.equal(steer().status, 'completed');
  await runner.fake.push(sdk.result({ user_message_uuids: [first, uuid(2)] }));
  assert.equal(ofType(runner.events, 'turn.started').length, 1);
  assert.equal(ofType(runner.events, 'turn.completed').length, 1);
  assertValid(runner.events);
});

test('a steer Claude has not taken in keeps the turn open; its reply\'s result closes it', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'one more thing', mode: 'steer' });
  await settle();
  await runner.fake.push(sdk.result({ user_message_uuid: first, user_message_uuids: [first], duration_ms: 1000, total_cost_usd: 0.01,
    usage: { input_tokens: 10, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 5 } }));
  assert.equal(ofType(runner.events, 'turn.completed').length, 0, 'held for the steer');
  await runner.fake.push(sdk.start('m3', null, null, { user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  await runner.fake.push(sdk.result({ user_message_uuid: uuid(2), user_message_uuids: [uuid(2)], duration_ms: 500, total_cost_usd: 0.03,
    usage: { input_tokens: 20, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 7 } }));
  const [done] = payloads(runner.events, 'turn.completed');
  assert.deepEqual([done.turn_id, done.status, done.duration_ms, done.cost_usd], [`turn:claude:${first}`, 'completed', 1500, 0.03]);
  assert.deepEqual(done.usage, { total_input_tokens: 30, output_tokens: 12 });
  assert.equal(ofType(runner.events, 'turn.started').length, 1);
  assertValid(runner.events);
});

test('a turn held for a steer closes, as completed, when Claude Code drops that steer', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'one more thing', mode: 'steer' });
  await settle();
  await runner.fake.push(sdk.assistant('m1', [{ type: 'text', text: 'Done.' }], null, { user_message_uuids: [first] }));
  await runner.fake.push(sdk.result({ user_message_uuid: first, user_message_uuids: [first], duration_ms: 900, total_cost_usd: 0.02,
    usage: { input_tokens: 11, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 4 } }));
  assert.equal(ofType(runner.events, 'turn.completed').length, 0, 'held for the steer');
  await runner.fake.push({ type: 'command_lifecycle', command_uuid: uuid(2), state: 'discarded', uuid: uuid(82), session_id: 's' });
  const [done] = payloads(runner.events, 'turn.completed');
  assert.deepEqual([done.turn_id, done.status, done.duration_ms, done.cost_usd], [`turn:claude:${first}`, 'completed', 900, 0.02]);
  assert.deepEqual(done.usage, { total_input_tokens: 11, output_tokens: 4 });
  const steer = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${uuid(2)}`).at(-1);
  assert.equal(steer.status, 'cancelled');
  assert.equal(runner.bridge.translator.openTurnId, null);
  // The next message starts a turn instead of queueing behind a stale one.
  runner.bridge.handle({ op: 'message', command_id: uuid(3), content: 'next' });
  await settle();
  assert.equal('priority' in runner.fake.state.prompts.at(-1), false);
  assert.equal(payloads(runner.events, 'turn.started').at(-1).turn_id, `turn:claude:${uuid(3)}`);
  assertValid(runner.events);
});

test('a held turn stays open while Claude runs a steer it took in, even when another steer is dropped', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  for (const n of [2, 3]) runner.bridge.handle({ op: 'message', command_id: uuid(n), content: `steer ${n}`, mode: 'steer' });
  await settle();
  await runner.fake.push(sdk.result({ user_message_uuid: first, user_message_uuids: [first] }));
  await runner.fake.push({ type: 'command_lifecycle', command_uuid: uuid(2), state: 'started', uuid: uuid(83), session_id: 's' });
  await runner.fake.push({ type: 'command_lifecycle', command_uuid: uuid(3), state: 'discarded', uuid: uuid(84), session_id: 's' });
  assert.equal(ofType(runner.events, 'turn.completed').length, 0, 'Claude is answering steer 2');
  await runner.fake.push(sdk.result({ user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  assert.deepEqual(payloads(runner.events, 'turn.completed').map((p) => [p.turn_id, p.status]), [[`turn:claude:${first}`, 'completed']]);
  assertValid(runner.events);
});

const itemOf = (runner, id) => payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${id}`).at(-1);

/** A runner with a turn running and one steer (uuid(2)) Claude hasn't taken in. */
async function steeredRunner(cancelResult) {
  const runner = createRunner();
  runner.fake.state.cancelResult = cancelResult;
  await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'also this', mode: 'steer' });
  await settle();
  return runner;
}

test('a steer its failed turn never took in is withdrawn: cancelled once Claude Code drops it', async () => {
  const runner = await steeredRunner(true);
  await runner.fake.push(sdk.result({ is_error: true, api_error_status: 500, result: 'API Error: 500' }));
  await settle();
  assert.deepEqual(runner.fake.state.withdrawn, [uuid(2)]);
  const history = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${uuid(2)}`);
  assert.deepEqual(history.map((p) => [p.status, p.delivery]), [['pending', 'steer'], ['pending', 'queue'], ['cancelled', 'queue']]);
  assertValid(runner.events);
});

test('a steer Claude Code would not drop stays queued, and opens its own turn when it runs', async () => {
  // Claude Code had already dequeued it (cancel answers false), or this CLI has no cancel at all.
  for (const cancelResult of [false, undefined, new Error('closed')]) {
    const runner = await steeredRunner(cancelResult);
    const first = uuid(1);
    await runner.fake.push(sdk.result({ is_error: true, api_error_status: 500, result: 'API Error: 500' }));
    await settle();
    assert.deepEqual(runner.fake.state.withdrawn, cancelResult === undefined ? [] : [uuid(2)]);
    const queued = itemOf(runner, uuid(2));
    assert.deepEqual([queued.status, queued.delivery, queued.turn_id], ['pending', 'queue', `turn:claude:${uuid(2)}`]);
    // Claude runs it next: the same frames that left an orphan turn before.
    await runner.fake.push({ type: 'command_lifecycle', command_uuid: uuid(2), state: 'started', uuid: uuid(80), session_id: 's' });
    await runner.fake.push(sdk.start('m9', null, null, { user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
    const started = payloads(runner.events, 'turn.started');
    assert.deepEqual(started.map((p) => [p.turn_id, p.user_item_id]), [
      [`turn:claude:${first}`, `item:claude:${first}`], [`turn:claude:${uuid(2)}`, `item:claude:${uuid(2)}`],
    ]);
    assert.equal(itemOf(runner, uuid(2)).status, 'completed');
    assertValid(runner.events);
  }
});

test('a queued steer Claude Code drops on its own is cancelled', async () => {
  const runner = await steeredRunner(undefined);
  await runner.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true, errors: ['boom'] }));
  await runner.fake.push({ type: 'command_lifecycle', command_uuid: uuid(2), state: 'discarded', uuid: uuid(81), session_id: 's' });
  assert.equal(itemOf(runner, uuid(2)).status, 'cancelled');
  assert.equal(ofType(runner.events, 'turn.started').length, 1);
});

test('an interrupted turn leaves its untaken steer queued and never withdraws it, even when the result beats the receipt', async () => {
  // Claude Code keeps queued messages through an interrupt (still_queued); the operator stopped the turn, not the steer.
  const other = createRunner();
  other.fake.state.cancelResult = true;
  await startTurn(other);
  other.bridge.handle({ op: 'message', command_id: uuid(3), content: 's', mode: 'steer' });
  await settle();
  let release;
  other.fake.state.interruptReceipt = new Promise((r) => { release = () => r({ still_queued: [uuid(3)] }); });
  other.bridge.handle({ op: 'interrupt' });
  await settle();
  await other.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true, terminal_reason: 'aborted_streaming' }));
  assert.equal(payloads(other.events, 'turn.completed')[0].status, 'interrupted');
  release();
  await settle();
  assert.deepEqual(other.fake.state.withdrawn, []);
  const queued = itemOf(other, uuid(3));
  assert.deepEqual([queued.status, queued.delivery, queued.turn_id], ['pending', 'queue', `turn:claude:${uuid(3)}`]);
  await other.fake.push(sdk.start('m9', null, null, { user_message_uuid: uuid(3), user_message_uuids: [uuid(3)] }));
  assert.equal(payloads(other.events, 'turn.started').at(-1).user_item_id, `item:claude:${uuid(3)}`);
  assertValid(other.events);
});

test('a steer moves to the queue when an interrupt leaves it queued', async () => {
  const other = createRunner();
  await startTurn(other);
  other.bridge.handle({ op: 'message', command_id: uuid(3), content: 's', mode: 'steer' });
  await settle();
  other.fake.state.interruptReceipt = { still_queued: [uuid(3)] };
  other.bridge.handle({ op: 'interrupt' });
  await settle();
  const moved = payloads(other.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${uuid(3)}`).at(-1);
  assert.deepEqual([moved.status, moved.delivery, moved.turn_id], ['pending', 'queue', `turn:claude:${uuid(3)}`]);
  await other.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true, terminal_reason: 'aborted_streaming' }));
  assert.equal(payloads(other.events, 'turn.completed')[0].status, 'interrupted');
  // Claude runs it next: it opens its own turn.
  await other.fake.push(sdk.start('m9', null, null, { user_message_uuid: uuid(3), user_message_uuids: [uuid(3)] }));
  assert.deepEqual(payloads(other.events, 'turn.started').map((p) => p.turn_id).at(-1), `turn:claude:${uuid(3)}`);
  assertValid(other.events);
});

test('an interrupt during a turn held for a steer closes it with its result; the steer stays queued and nothing escalates', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'one more thing', mode: 'steer' });
  await settle();
  await runner.fake.push(sdk.result({ user_message_uuid: first, user_message_uuids: [first], duration_ms: 700, total_cost_usd: 0.02 }));
  assert.equal(ofType(runner.events, 'turn.completed').length, 0, 'held for the steer');
  runner.fake.state.interruptReceipt = { still_queued: [uuid(2)] };
  assert.equal(runner.bridge.handle({ op: 'interrupt' }), null);
  await settle();
  const [done] = payloads(runner.events, 'turn.completed');
  assert.deepEqual([done.turn_id, done.status, done.duration_ms, done.cost_usd], [`turn:claude:${first}`, 'completed', 700, 0.02]);
  assert.equal(runner.bridge.translator.openTurnId, null);
  const steer = itemOf(runner, uuid(2));
  assert.deepEqual([steer.status, steer.delivery, steer.turn_id], ['pending', 'queue', `turn:claude:${uuid(2)}`]);
  // The escalation ended with the turn: Claude Code is never closed, nothing is reported.
  clock.advance(3 * INTERRUPT_TIMEOUT_MS);
  await settle();
  assert.equal(runner.fake.state.closed, false);
  assert.equal(payloads(runner.events, 'notice').some((p) => p.code === 'interrupt_unresponsive'), false);
  assert.deepEqual(runner.fake.state.withdrawn, []);
  // Claude runs the steer next, as its own turn.
  await runner.fake.push(sdk.start('m9', null, null, { user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  assert.equal(payloads(runner.events, 'turn.started').at(-1).turn_id, `turn:claude:${uuid(2)}`);
  assert.equal(itemOf(runner, uuid(2)).status, 'completed');
  assertValid(runner.events);
});

test('a queued message waits for the running turn, then opens its own', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'next please', mode: 'queue' });
  // A start while a turn runs waits as well.
  runner.bridge.handle({ op: 'message', command_id: uuid(3), content: 'and this' });
  await settle();
  assert.deepEqual(runner.fake.state.prompts.slice(1).map((m) => m.priority), ['later', 'later']);
  const items = () => new Map(payloads(runner.events, 'item.upserted').map((p) => [p.item_id, p]));
  assert.deepEqual([items().get(`item:claude:${uuid(2)}`).status, items().get(`item:claude:${uuid(2)}`).delivery], ['pending', 'queue']);
  await runner.fake.push(sdk.result({ user_message_uuids: [first] }));
  await runner.fake.push(sdk.start('m2', null, null, { user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  await runner.fake.push(sdk.result({ user_message_uuids: [uuid(2)] }));
  await runner.fake.push(sdk.start('m3', null, null, { user_message_uuid: uuid(3), user_message_uuids: [uuid(3)] }));
  await runner.fake.push(sdk.result({ user_message_uuids: [uuid(3)] }));
  assert.deepEqual(payloads(runner.events, 'turn.started').map((p) => [p.turn_id, p.user_item_id]), [
    [`turn:claude:${first}`, `item:claude:${first}`],
    [`turn:claude:${uuid(2)}`, `item:claude:${uuid(2)}`],
    [`turn:claude:${uuid(3)}`, `item:claude:${uuid(3)}`],
  ]);
  assert.equal(items().get(`item:claude:${uuid(3)}`).status, 'completed');
  assertValid(runner.events);
});

test('a CLI that never echoes: the oldest queued message is the one Claude runs next', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'next please', mode: 'queue' });
  await settle();
  await runner.fake.push(sdk.result()); // no echo fields, ever
  await runner.fake.push(sdk.start('m2'));
  await runner.fake.push(sdk.result());
  assert.deepEqual(payloads(runner.events, 'turn.started').map((p) => [p.turn_id, p.user_item_id]), [
    [`turn:claude:${first}`, `item:claude:${first}`],
    [`turn:claude:${uuid(2)}`, `item:claude:${uuid(2)}`],
  ]);
  assert.equal(itemOf(runner, uuid(2)).status, 'completed');
  assertValid(runner.events);
});

test('a turn Claude starts itself, before a queued message runs, leaves that message waiting for its own turn', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'next please', mode: 'queue' });
  await settle();
  await runner.fake.push(sdk.result({ user_message_uuid: first, user_message_uuids: [first] }));
  // A background task's wake: its first stream event names no user message.
  const wake = sdk.start('m_wake');
  await runner.fake.push(wake);
  assert.deepEqual([itemOf(runner, uuid(2)).status, itemOf(runner, uuid(2)).delivery], ['pending', 'queue']);
  await runner.fake.push(sdk.result());
  // Then Claude Code runs the queued message, and names it.
  await runner.fake.push(sdk.start('m2', null, null, { user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  await runner.fake.push(sdk.result({ user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  const started = payloads(runner.events, 'turn.started').map((p) => [p.turn_id, p.user_item_id]);
  assert.deepEqual(started, [
    [`turn:claude:${first}`, `item:claude:${first}`],
    [`turn:claude:${wake.uuid}`, undefined],
    [`turn:claude:${uuid(2)}`, `item:claude:${uuid(2)}`],
  ]);
  assert.equal(new Set(started.map(([id]) => id)).size, started.length, 'every turn id once');
  // The queued message was taken in by its own turn, not by the wake.
  const history = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${uuid(2)}`);
  const completedAt = runner.events.findIndex((e) => e.type === 'item.upserted' && e.payload.item_id === `item:claude:${uuid(2)}` && e.payload.status === 'completed');
  const ownTurnAt = runner.events.findIndex((e) => e.type === 'turn.started' && e.payload.turn_id === `turn:claude:${uuid(2)}`);
  assert.equal(history.at(-1).status, 'completed');
  assert.ok(completedAt > ownTurnAt, 'completed only once its own turn started');
  assert.deepEqual(payloads(runner.events, 'turn.completed').map((p) => p.status), ['completed', 'completed', 'completed']);
  assertValid(runner.events);
});

test('a turn id is never reused: a stale echo of a message already run opens a turn of its own', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  await runner.fake.push(sdk.result({ user_message_uuid: first, user_message_uuids: [first] }));
  const stale = sdk.start('m_again', null, null, { user_message_uuid: first, user_message_uuids: [first] });
  await runner.fake.push(stale);
  await runner.fake.push(sdk.result());
  assert.deepEqual(payloads(runner.events, 'turn.started').map((p) => p.turn_id), [`turn:claude:${first}`, `turn:claude:${stale.uuid}`]);
  assertValid(runner.events);
});

const replyTurn = (runner, text) => payloads(runner.events, 'item.upserted')
  .find((p) => p.kind === 'assistant_message' && p.text === text)?.turn_id;

test('a start sent while Claude Code still holds a steer an interrupt kept waits behind it; each reply lands in its own turn', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(3), content: 'steer', mode: 'steer' });
  await settle();
  runner.fake.state.interruptReceipt = { still_queued: [uuid(3)] };
  runner.bridge.handle({ op: 'interrupt' });
  await settle();
  await runner.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true, terminal_reason: 'aborted_streaming' }));
  assert.equal(runner.bridge.translator.openTurnId, null);
  // No turn is open, but Claude Code still holds the steer: the new message waits behind it.
  runner.bridge.handle({ op: 'message', command_id: uuid(4), content: 'new' });
  await settle();
  assert.equal(runner.fake.state.prompts.at(-1).priority, 'later');
  const waiting = itemOf(runner, uuid(4));
  assert.deepEqual([waiting.status, waiting.delivery, waiting.turn_id], ['pending', 'queue', `turn:claude:${uuid(4)}`]);
  assert.equal(runner.bridge.translator.openTurnId, null);
  assert.equal(payloads(runner.events, 'turn.started').length, 1);
  // Claude Code runs the steer first, then the new message.
  await runner.fake.push(sdk.start('m3', null, null, { user_message_uuid: uuid(3), user_message_uuids: [uuid(3)] }));
  await runner.fake.push(sdk.assistant('m3', [{ type: 'text', text: 'reply to steer' }]));
  await runner.fake.push(sdk.result({ user_message_uuid: uuid(3), user_message_uuids: [uuid(3)] }));
  assert.equal(itemOf(runner, uuid(4)).status, 'pending');
  await runner.fake.push(sdk.start('m4', null, null, { user_message_uuid: uuid(4), user_message_uuids: [uuid(4)] }));
  await runner.fake.push(sdk.assistant('m4', [{ type: 'text', text: 'reply to new' }]));
  await runner.fake.push(sdk.result({ user_message_uuid: uuid(4), user_message_uuids: [uuid(4)] }));
  assert.deepEqual(payloads(runner.events, 'turn.started').map((p) => [p.turn_id, p.user_item_id]), [
    [`turn:claude:${first}`, `item:claude:${first}`],
    [`turn:claude:${uuid(3)}`, `item:claude:${uuid(3)}`],
    [`turn:claude:${uuid(4)}`, `item:claude:${uuid(4)}`],
  ]);
  assert.equal(replyTurn(runner, 'reply to steer'), `turn:claude:${uuid(3)}`);
  assert.equal(replyTurn(runner, 'reply to new'), `turn:claude:${uuid(4)}`);
  assert.deepEqual([itemOf(runner, uuid(3)).status, itemOf(runner, uuid(4)).status], ['completed', 'completed']);
  assertValid(runner.events);
});

test('a start sent after a turn completes with a message still queued waits behind it, on a CLI that never echoes too', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'queued', mode: 'queue' });
  await settle();
  await runner.fake.push(sdk.result()); // no echo fields, ever
  assert.equal(runner.bridge.translator.openTurnId, null);
  runner.bridge.handle({ op: 'message', command_id: uuid(3), content: 'new' });
  await settle();
  assert.equal(runner.fake.state.prompts.at(-1).priority, 'later');
  assert.equal(itemOf(runner, uuid(3)).delivery, 'queue');
  // Claude Code's own queue order: the queued message, then the new one.
  await runner.fake.push(sdk.start('m2'));
  await runner.fake.push(sdk.assistant('m2', [{ type: 'text', text: 'reply to queued' }]));
  await runner.fake.push(sdk.result());
  await runner.fake.push(sdk.start('m3'));
  await runner.fake.push(sdk.assistant('m3', [{ type: 'text', text: 'reply to new' }]));
  await runner.fake.push(sdk.result());
  assert.deepEqual(payloads(runner.events, 'turn.started').map((p) => [p.turn_id, p.user_item_id]), [
    [`turn:claude:${first}`, `item:claude:${first}`],
    [`turn:claude:${uuid(2)}`, `item:claude:${uuid(2)}`],
    [`turn:claude:${uuid(3)}`, `item:claude:${uuid(3)}`],
  ]);
  assert.equal(replyTurn(runner, 'reply to queued'), `turn:claude:${uuid(2)}`);
  assert.equal(replyTurn(runner, 'reply to new'), `turn:claude:${uuid(3)}`);
  assertValid(runner.events);
});

test('with nothing queued, a start opens its turn at once', async () => {
  const runner = createRunner();
  const first = await startTurn(runner);
  await runner.fake.push(sdk.result({ user_message_uuid: first, user_message_uuids: [first] }));
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'again' });
  await settle();
  assert.equal(runner.fake.state.prompts.at(-1).priority, undefined);
  assert.equal(runner.bridge.translator.openTurnId, `turn:claude:${uuid(2)}`);
  assert.deepEqual([itemOf(runner, uuid(2)).status, itemOf(runner, uuid(2)).delivery], ['completed', 'start']);
  assertValid(runner.events);
});

test('interrupt escalates: interrupt, then close after 10 s, then a notice after 10 s more', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  runner.fake.state.hangOnClose = true;
  assert.equal(runner.bridge.handle({ op: 'interrupt' }), null);
  await settle();
  assert.equal(runner.fake.state.interrupts, 1);
  clock.advance(INTERRUPT_TIMEOUT_MS - 1);
  assert.equal(runner.fake.state.closed, false);
  clock.advance(1);
  assert.equal(runner.fake.state.closed, true);
  clock.advance(INTERRUPT_TIMEOUT_MS);
  const [n] = payloads(runner.events, 'notice').filter((p) => p.code === 'interrupt_unresponsive');
  assert.equal(n.level, 'warning');
  assert.equal(n.turn_id, `turn:claude:${uuid(1)}`);
  assertValid(runner.events);
});

test('a message sent while an escalated interrupt is closing the query waits, then goes to a new query that resumes by id', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  runner.fake.state.hangOnClose = true;
  runner.bridge.handle({ op: 'interrupt' });
  await settle();
  clock.advance(INTERRUPT_TIMEOUT_MS);
  assert.equal(runner.fake.state.closed, true);
  assert.equal(runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'next' }), null);
  await settle();
  assert.equal(runner.fake.state.prompts.length, 1, 'not sent into the closing query');
  assert.equal(runner.bridge.waitingMessages, 1);
  await runner.fake.end();
  await settle();
  assert.equal(runner.fake.state.calls, 2);
  assert.equal(runner.fake.state.options.resume, CONV);
  assert.equal(runner.fake.state.prompts.at(-1).uuid, uuid(2));
  const item = payloads(runner.events, 'item.upserted').filter((p) => p.item_id === `item:claude:${uuid(2)}`).at(-1);
  assert.equal(item.status, 'completed', 'not cancelled with the closed query');
  assert.equal(runner.bridge.waitingMessages, 0);
  assertValid(runner.events);
});

test('an interrupt that closes the query ends the turn as interrupted; one that lands in time never escalates', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  runner.bridge.handle({ op: 'interrupt' });
  await settle();
  clock.advance(INTERRUPT_TIMEOUT_MS);
  await settle();
  assert.equal(runner.fake.state.closed, true);
  const [done] = payloads(runner.events, 'turn.completed');
  assert.equal(done.status, 'interrupted');
  clock.advance(INTERRUPT_TIMEOUT_MS);
  assert.equal(payloads(runner.events, 'notice').some((p) => p.code === 'interrupt_unresponsive'), false);

  const quick = createRunner({ clock });
  await startTurn(quick);
  quick.bridge.handle({ op: 'interrupt' });
  await settle();
  await quick.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true }));
  clock.advance(3 * INTERRUPT_TIMEOUT_MS);
  assert.equal(quick.fake.state.closed, false);
  assert.equal(payloads(quick.events, 'turn.completed')[0].status, 'interrupted');
  // Nothing running: nothing to interrupt.
  assert.equal(quick.bridge.handle({ op: 'interrupt' }), null);
  assertValid([...runner.events, ...quick.events]);
});

test('a model request silent for 10 minutes fails the turn as stalled; a long tool call does not', async () => {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  await startTurn(runner);
  // A tool that runs for an hour: no model request is pending.
  await runner.fake.push(sdk.assistant('m1', [sdk.toolUse('toolu_long', 'Bash', { command: 'make test' })]));
  clock.advance(60 * 60 * 1000);
  assert.equal(ofType(runner.events, 'turn.completed').length, 0);
  await runner.fake.push(sdk.toolResult('toolu_long', 'ok'));
  await runner.fake.push(sdk.system('status', { status: 'requesting' }));
  clock.advance(STALL_MS - 1);
  // A frame proves the request is alive; only a new request re-arms the watch.
  await runner.fake.push(sdk.start('m2'));
  clock.advance(STALL_MS);
  assert.equal(ofType(runner.events, 'turn.completed').length, 0);
  await runner.fake.push(sdk.system('status', { status: 'requesting' }));
  clock.advance(STALL_MS);
  await settle();
  const [done] = payloads(runner.events, 'turn.completed');
  assert.deepEqual([done.status, done.failure.class, done.failure.code, done.failure.retryable], ['failed', 'transport_error', 'stalled', true]);
  assert.equal(runner.fake.state.interrupts, 1);
  // Claude Code answered the interrupt: nothing escalates.
  clock.advance(3 * INTERRUPT_TIMEOUT_MS);
  assert.equal(runner.fake.state.closed, false);
  assert.equal(payloads(runner.events, 'notice').some((p) => p.code === 'interrupt_unresponsive'), false);
  assertValid(runner.events);
});

test('a stalled query that ignores the interrupt is closed after 10 s, and reported when the close hangs too', async () => {
  for (const hangOnClose of [true, false]) {
    const clock = fakeClock();
    const runner = createRunner({ clock });
    await startTurn(runner);
    runner.fake.state.interruptReceipt = new Promise(() => {}); // Claude Code never answers
    runner.fake.state.hangOnClose = hangOnClose;
    await runner.fake.push(sdk.system('status', { status: 'requesting' }));
    clock.advance(STALL_MS);
    await settle();
    assert.equal(payloads(runner.events, 'turn.completed')[0].failure.code, 'stalled');
    assert.equal(runner.fake.state.interrupts, 1);
    clock.advance(INTERRUPT_TIMEOUT_MS - 1);
    assert.equal(runner.fake.state.closed, false);
    clock.advance(1);
    assert.equal(runner.fake.state.closed, true);
    await settle();
    clock.advance(INTERRUPT_TIMEOUT_MS);
    const unresponsive = payloads(runner.events, 'notice').filter((p) => p.code === 'interrupt_unresponsive');
    if (hangOnClose) {
      assert.deepEqual(unresponsive.map((n) => [n.level, n.turn_id]), [['warning', `turn:claude:${uuid(1)}`]]);
    } else {
      // The close ended the query: nothing to report, and the next message resumes in a new one.
      assert.equal(unresponsive.length, 0);
      runner.fake.state.interruptReceipt = { still_queued: [] };
      runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'again' });
      await settle();
      assert.equal(runner.fake.state.calls, 2);
      assert.equal(payloads(runner.events, 'turn.started').at(-1).turn_id, `turn:claude:${uuid(2)}`);
      // An interrupt of that turn escalates on its own.
      runner.bridge.handle({ op: 'interrupt' });
      await settle();
      clock.advance(INTERRUPT_TIMEOUT_MS);
      assert.equal(runner.fake.state.closed, true);
    }
    assertValid(runner.events);
  }
});

/** A runner whose first turn the watchdog failed; Claude Code answered the interrupt. */
async function stalledRunner() {
  const clock = fakeClock();
  const runner = createRunner({ clock });
  const first = await startTurn(runner);
  await runner.fake.push(sdk.system('status', { status: 'requesting' }));
  clock.advance(STALL_MS);
  await settle();
  assert.deepEqual(payloads(runner.events, 'turn.completed').map((p) => [p.turn_id, p.status, p.failure.code]),
    [[`turn:claude:${first}`, 'failed', 'stalled']]);
  return { runner, first };
}

test('after the watchdog fails a turn, its late frames and result touch no other turn, and a retry waits for its own', async () => {
  const { runner, first } = await stalledRunner();
  // The operator retries at once. Claude Code is still in the stalled turn: the retry waits.
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'again' });
  await settle();
  assert.equal(runner.fake.state.prompts.at(-1).priority, 'later');
  assert.deepEqual([itemOf(runner, uuid(2)).status, itemOf(runner, uuid(2)).delivery], ['pending', 'queue']);
  assert.equal(runner.bridge.translator.openTurnId, null);
  // The stalled request's late frames, then the interrupted turn's result.
  await runner.fake.push(sdk.start('m_late'));
  await runner.fake.push(sdk.assistant('m_late', [{ type: 'text', text: 'late text' }]));
  await runner.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true, terminal_reason: 'aborted_streaming',
    user_message_uuid: first, user_message_uuids: [first], total_cost_usd: 0.5 }));
  assert.equal(payloads(runner.events, 'turn.started').length, 1, 'the late frames opened no turn');
  assert.equal(payloads(runner.events, 'turn.completed').length, 1, 'the late result closed nothing');
  assert.equal(replyTurn(runner, 'late text'), undefined);
  assert.equal(itemOf(runner, uuid(2)).status, 'pending');
  // The retry runs as its own turn and ends with its own result.
  await runner.fake.push(sdk.start('m2', null, null, { user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  await runner.fake.push(sdk.assistant('m2', [{ type: 'text', text: 'reply to retry' }]));
  await runner.fake.push(sdk.result({ user_message_uuid: uuid(2), user_message_uuids: [uuid(2)], total_cost_usd: 0.7 }));
  assert.deepEqual(payloads(runner.events, 'turn.started').map((p) => [p.turn_id, p.user_item_id]), [
    [`turn:claude:${first}`, `item:claude:${first}`],
    [`turn:claude:${uuid(2)}`, `item:claude:${uuid(2)}`],
  ]);
  const done = payloads(runner.events, 'turn.completed');
  assert.deepEqual(done.map((p) => [p.turn_id, p.status]), [[`turn:claude:${first}`, 'failed'], [`turn:claude:${uuid(2)}`, 'completed']]);
  assert.ok(Math.abs(done[1].cost_usd - 0.2) < 1e-9, 'the stalled turn\'s spend is not the retry\'s');
  assert.equal(replyTurn(runner, 'reply to retry'), `turn:claude:${uuid(2)}`);
  assert.equal(runner.fake.state.closed, false);
  assertValid(runner.events);
});

test('a stalled turn\'s late approval files under it; after its result, the next message starts as usual', async () => {
  const { runner, first } = await stalledRunner();
  ask(runner, 'Bash', { command: 'ls' }, { toolUseID: 'toolu_late' });
  const [req] = payloads(runner.events, 'request.opened');
  assert.equal(req.turn_id, `turn:claude:${first}`);
  assert.equal(payloads(runner.events, 'turn.started').length, 1, 'the late ask opened no turn');
  assert.equal(runner.bridge.handle({ op: 'respond', request_id: req.request_id, decision: 'decline' }), null);
  await runner.fake.push(sdk.start('m_late')); // a CLI that never echoes, too
  await runner.fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true, terminal_reason: 'aborted_streaming' }));
  assert.deepEqual([payloads(runner.events, 'turn.started').length, payloads(runner.events, 'turn.completed').length], [1, 1]);
  // Claude Code is done with that turn: a new message opens its turn at once.
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'next' });
  await settle();
  assert.equal(runner.fake.state.prompts.at(-1).priority, undefined);
  assert.equal(runner.bridge.translator.openTurnId, `turn:claude:${uuid(2)}`);
  assertValid(runner.events);
});

test('when Claude Code names the waiting retry with no result for the stalled turn, the retry\'s turn opens', async () => {
  const { runner, first } = await stalledRunner();
  runner.bridge.handle({ op: 'message', command_id: uuid(2), content: 'again' });
  await settle();
  await runner.fake.push(sdk.start('m2', null, null, { user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  assert.equal(runner.bridge.translator.openTurnId, `turn:claude:${uuid(2)}`);
  await runner.fake.push(sdk.result({ user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  assert.deepEqual(payloads(runner.events, 'turn.completed').map((p) => [p.turn_id, p.status]),
    [[`turn:claude:${first}`, 'failed'], [`turn:claude:${uuid(2)}`, 'completed']]);
  assertValid(runner.events);
});

test('get_usage reports plan limits when the SDK can, and says so when it can\'t', async () => {
  const runner = createRunner();
  runner.fake.state.usageResponse = {
    rate_limits_available: true,
    rate_limits: { five_hour: { utilization: 42.5, resets_at: '2026-12-08T21:00:00Z' }, seven_day: { utilization: 100, resets_at: null }, seven_day_opus: null },
  };
  assert.equal(runner.bridge.handle({ op: 'get_usage' }), null);
  await settle();
  assert.deepEqual(runner.fake.state.usageOptions, { skipBehaviors: true });
  assert.deepEqual(payloads(runner.events, 'usage.updated')[0], {
    rate_limits: [
      { window: 'five_hour', status: 'allowed', used_percent: 42.5, resets_at: '2026-12-08T21:00:00.000Z' },
      { window: 'seven_day', status: 'rejected', used_percent: 100 },
    ],
    rate_limits_available: true,
  });
  const missing = createRunner(); // no experimental call on this query
  missing.bridge.handle({ op: 'get_usage' });
  await settle();
  assert.deepEqual(payloads(missing.events, 'usage.updated')[0], { rate_limits_available: false });
  const failing = createRunner();
  failing.fake.state.usageResponse = new Error('not signed in');
  failing.bridge.handle({ op: 'get_usage' });
  await settle();
  assert.deepEqual(payloads(failing.events, 'usage.updated')[0], { rate_limits_available: false });
  assertValid([...runner.events, ...missing.events, ...failing.events]);
});

test('the SDK hooks report and return {}, next to hooks already given', async () => {
  const mine = async () => ({ continue: true });
  const runner = createRunner({ options: { hooks: { Stop: [{ hooks: [mine] }] } } });
  await startTurn(runner);
  const { hooks } = runner.fake.state.options;
  assert.deepEqual(Object.keys(hooks).sort(), [...HOOK_EVENTS].sort());
  assert.equal(hooks.Stop.length, 2);
  assert.equal(hooks.Stop[0].hooks[0], mine);
  const run = (name, input) => hooks[name].at(-1).hooks[0](input, undefined, { signal: signal() });
  assert.deepEqual(await run('Stop', { hook_event_name: 'Stop', stop_hook_active: false }), {});
  assert.deepEqual(await run('SubagentStart', { hook_event_name: 'SubagentStart', agent_id: 'a1', agent_type: 'Explore' }), {});
  assert.deepEqual(await run('SubagentStop', { hook_event_name: 'SubagentStop', agent_id: 'a1', agent_type: 'Explore' }), {});
  assert.deepEqual(await run('Notification', { hook_event_name: 'Notification', message: 'Claude needs your permission', notification_type: 'permission_prompt' }), {});
  assert.deepEqual(await run('PreCompact', { hook_event_name: 'PreCompact', trigger: 'auto' }), {});
  const codes = payloads(runner.events, 'notice').map((n) => n.code);
  assert.deepEqual(codes, ['hook_stop', 'hook_subagent_start', 'hook_subagent_stop', 'hook_notification', 'hook_pre_compact']);
  assert.deepEqual(payloads(runner.events, 'notice')[1].data, { hook_event_name: 'SubagentStart', agent_id: 'a1', agent_type: 'Explore' });
  assertValid(runner.events);
});

test('the bridge takes the query options as parameters; the spike\'s defaults stay', async () => {
  const legacy = sidecarOptions({ cwd: '/w', claude: '/bin/claude', env: {} });
  assert.deepEqual([legacy.permissionMode, legacy.settings, 'effort' in legacy, 'extraArgs' in legacy], ['default', { disableAllHooks: true }, false, false]);
  const o = sidecarOptions({
    cwd: '/w', claude: '/bin/claude', env: { CLAUDECODE: '1', PATH: '/bin' }, resume: 'sdk-9', model: 'claude-opus-5-5',
    permissionMode: 'acceptEdits', effort: 'high', thinkingDisplay: 'summarized', disableSettingsHooks: false,
  });
  assert.deepEqual([o.permissionMode, o.effort, o.resume, o.model, 'settings' in o, o.extraArgs],
    ['acceptEdits', 'high', 'sdk-9', 'claude-opus-5-5', false, { 'thinking-display': 'summarized' }]);
  assert.equal('CLAUDECODE' in o.env, false);
  const runner = createRunner({ options: o });
  await startTurn(runner);
  const used = runner.fake.state.options;
  assert.equal(used.includePartialMessages, true);
  assert.equal(used.forwardSubagentText, true);
  // A suggested next message after each turn (crow#1734): the stdio
  // session's options ask for it, and the bridge passes that on.
  assert.equal(used.promptSuggestions, true);
  assert.equal(typeof used.canUseTool, 'function');
  assert.equal(used.resume, 'sdk-9');
  assert.equal(used.permissionMode, 'acceptEdits');
});

// The review on PR #1737: the options' builder owns the default
// (`runnerQueryOptions`, `sidecarOptions`); the bridge adds none of its own.
test('the bridge passes the session\'s promptSuggestions to the query unchanged (crow#1734)', async () => {
  const off = createRunner({ options: { ...sidecarOptions({ cwd: '/w', claude: '/bin/claude', env: {} }), promptSuggestions: false } });
  await startTurn(off);
  assert.equal(off.fake.state.options.promptSuggestions, false);
  const unsaid = createRunner();
  await startTurn(unsaid);
  assert.equal('promptSuggestions' in unsaid.fake.state.options, false);
});

test('shutdown closes the query, ends the open turn as interrupted and says the session ended', async () => {
  const runner = createRunner();
  await startTurn(runner);
  await runner.bridge.shutdown(1000);
  const types = runner.events.map((e) => e.type);
  assert.deepEqual(types.slice(-2), ['turn.completed', 'session.ended']);
  assert.equal(payloads(runner.events, 'turn.completed')[0].status, 'interrupted');
  assert.deepEqual(payloads(runner.events, 'session.ended')[0], { reason: 'stopped' });
  assert.match(runner.bridge.handle({ op: 'message', command_id: uuid(9), content: 'x' }), /stopping/);
  assertValid(runner.events);
});

test('a refused command is a command_error notice', () => {
  const runner = createRunner();
  runner.bridge.commandError({ op: 'respond', request_id: 'request:claude:x' }, 'no pending request request:claude:x');
  assert.deepEqual(runner.events[0].payload, {
    level: 'error', code: 'command_error', text: 'no pending request request:claude:x',
    data: { op: 'respond', request_id: 'request:claude:x' },
  });
  assertValid(runner.events);
});

test('the canonical bridge needs no session to emit, and every event carries the session id', () => {
  const events = [];
  const bridge = createCanonicalBridge({ query: () => { throw new Error('unused'); }, emit: (e) => events.push(e), sessionId: SESSION_ID });
  bridge.commandError(null, 'not JSON');
  assert.equal(events[0].session_id, SESSION_ID);
  assert.equal(events[0].v, 1);
  assert.equal(events[0].runner_seq, 1);
});

// The real sidecar.mjs: it refuses to start without a Crow session id, and
// otherwise answers bad commands with contract events.
function runSidecar(args, lines, extraEnv = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, ['sidecar.mjs', '--cwd', process.cwd(), '--claude', '/nonexistent/claude', ...args], {
      cwd: new URL('.', import.meta.url), stdio: ['pipe', 'pipe', 'pipe'],
      // Claude in Chrome's default is read from this (missing) config folder,
      // never the operator's ~/.claude.json.
      env: { ...process.env, CLAUDE_CONFIG_DIR: '/nonexistent/crow-test-claude-config', ...extraEnv },
    });
    const out = [];
    let stderr = '';
    child.stderr.on('data', (d) => { stderr += d; });
    createInterface({ input: child.stdout }).on('line', (l) => out.push(JSON.parse(l)));
    child.once('error', reject);
    child.once('exit', (code) => resolve({ code, out, stderr }));
    for (const l of lines) child.stdin.write(l + '\n');
    child.stdin.end();
  });
}

test('sidecar.mjs needs --session-id, and never takes the id from the environment', async () => {
  // CROW_SESSION_ID can name the terminal that started crowd, not this session.
  for (const args of [['--protocol', 'canonical'], []]) {
    const { code, out, stderr } = await runSidecar(args, [], { CROW_SESSION_ID: SESSION_ID });
    assert.equal(code, 2);
    assert.equal(out[0].type, 'hello');
    assert.match(stderr, /--session-id/);
  }
  const bad = await runSidecar(['--protocol', 'canonical', '--session-id', 'not-a-uuid'], []);
  assert.equal(bad.code, 2);
});

test('sidecar.mjs speaks only the canonical protocol: the chat spike\'s legacy one exits 2', async () => {
  const { code, out, stderr } = await runSidecar(['--protocol', 'legacy', '--session-id', SESSION_ID], []);
  assert.equal(code, 2);
  assert.equal(out[0].type, 'hello');
  assert.match(stderr, /--protocol must be canonical/);
});

test('the session flags are checked at spawn: a bad --permission-mode, --effort or --thinking-display exits 2', async () => {
  assert.equal(sessionFlagProblem({}), null);
  assert.equal(sessionFlagProblem({ permissionMode: 'plan', effort: 'xhigh', thinkingDisplay: 'omitted' }), null);
  assert.match(sessionFlagProblem({ permissionMode: 'yolo' }), /^--permission-mode must be one of default, acceptEdits,/);
  assert.match(sessionFlagProblem({ effort: 'extreme' }), /^--effort must be one of low, medium, high, xhigh, max$/);
  assert.match(sessionFlagProblem({ thinkingDisplay: 'full' }), /^--thinking-display must be one of summarized, omitted$/);
  for (const [flag, value] of [['--permission-mode', 'yolo'], ['--effort', 'extreme'], ['--thinking-display', 'full']]) {
    const { code, stderr } = await runSidecar(['--session-id', SESSION_ID, flag, value], []);
    assert.equal(code, 2, `${flag} ${value}`);
    assert.match(stderr, new RegExp(`${flag} must be one of`));
  }
  const ok = await runSidecar(['--protocol', 'canonical', '--session-id', SESSION_ID,
    '--permission-mode', 'acceptEdits', '--effort', 'high', '--thinking-display', 'summarized'], []);
  assert.equal(ok.code, 0);
});

test('sidecar.mjs --protocol canonical speaks the contract', async () => {
  const { code, out } = await runSidecar(['--protocol', 'canonical', '--session-id', SESSION_ID],
    ['not json', JSON.stringify({ op: 'respond', request_id: 'request:claude:nope', decision: 'accept' })]);
  assert.equal(code, 0);
  assert.equal(out[0].type, 'hello');
  const events = out.slice(1);
  assert.deepEqual(events.map((e) => [e.type, e.payload.code || e.payload.reason]),
    [['notice', 'command_error'], ['notice', 'command_error'], ['session.ended', 'stopped']]);
  assert.equal(events[1].payload.data.request_id, 'request:claude:nope');
  assertValid(events);
});
