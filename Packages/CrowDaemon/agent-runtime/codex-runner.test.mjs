// node --test — the Codex runner (crow#1870): codex-bridge.mjs drives one
// `codex app-server` and codex-events.mjs turns what it says into the runtime
// event contract. The runner transcripts in fixtures/codex/runner/ play
// through the real bridge and client over the replay peer and must give the
// `codex-*.json` goldens exactly; the rest runs the bridge over a fake client
// the test answers by hand. No Codex, no network.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import { PassThrough } from 'node:stream';
import {
  BRIEF_ENTRY_MAX_BYTES, CLOSING_WAIT_MS, CODEX_MODE_POLICIES, GATEWAY_KEY_ENV, GATEWAY_SESSION_ENV, GATEWAY_VERSION_ENV, LOAD_TIMEOUT_MS, RETIRED_EXIT_WAIT_MS,
  briefEntries, codexSandboxPolicy, codexStartProblem, codexThreadConfig, codexUserInput, createCodexBridge, enabledProjectLayers,
  resumeRefusal, reviewIsolationConfig, upstreamForAccount,
} from './codex-bridge.mjs';
import {
  MAX_CLOSED_TURNS, MAX_HELD_FRAMES, MAX_HELD_KEYS, MAX_KEPT_SUBAGENTS, classifyCodexError, codexIds, codexRateLimits, codexTodos, codexTurnUsage, commandLine,
  PROGRESS_FLUSH_MS, createCodexTranslator, fileChangeOf, unifiedDiffHunks, usageDelta,
} from './codex-events.mjs';
import { MAX_TOOL_PROGRESS_CHARS } from './runtime-events.mjs';
import { RPC_ERRORS, createCodexAppServerClient } from './codex-app-server.mjs';
import { HISTORY_READ_TIMEOUT_MS } from './codex-history.mjs';
import { REQUEST_COMMAND_MAX, describeCodexRequest, formContent, formQuestions, permissionsAsked } from './codex-requests.mjs';
import { CODEX_QUESTION_BRIEF, codexBrief } from './question-brief.mjs';
import { createRunner } from './runner-core.mjs';
import { createJournal } from './runner-journal.mjs';
import { CONTRACT_FIXTURES, SESSION_ID, fakeClock, readContractFixture, schemaErrors, uuid } from './fixtures/harness.mjs';
import { RUNNER_SCENARIOS, playRunnerTranscript, readRunnerTranscript } from './fixtures/codex/runner-harness.mjs';
import { transcriptSchemaErrors } from './fixtures/codex/schema.mjs';

function assertValid(events) {
  for (const e of events) {
    const errors = schemaErrors(e);
    assert.equal(errors, null, `${e.type} fails schema.json: ${JSON.stringify(errors)}\n${JSON.stringify(e)}`);
  }
}

const tick = () => new Promise((resolve) => setImmediate(resolve));
/** runner-core's `taskWake`: after a task ends with no turn open, an idle stop waits this long for a turn that reads it. */
const TASK_WAKE_MS = 5_000;
async function flush() { for (let i = 0; i < 20; i += 1) await tick(); }

// --- The goldens ---------------------------------------------------------------

test('every runner transcript has a codex-* golden, and every codex-* golden a transcript', () => {
  const goldens = readdirSync(CONTRACT_FIXTURES).filter((f) => /^codex-.*\.json$/.test(f))
    .map((f) => f.replace(/^codex-/, '').replace(/\.json$/, '')).sort();
  assert.deepEqual(RUNNER_SCENARIOS, goldens);
  // The ticket's scenarios (crow#1870), each one recorded.
  for (const name of ['plain-answer', 'command', 'multi-file-edit', 'mcp-call', 'web-search', 'plan-update', 'subagent', 'usage-limit', 'resume']) {
    assert.ok(RUNNER_SCENARIOS.includes(name), name);
  }
  // crow#1871's: approvals, an elicitation, a question, a steer, interrupts and option changes.
  for (const name of ['command-approval', 'file-change-approval', 'elicitation', 'question', 'steer', 'interrupt', 'interrupt-approval', 'set-options']) {
    assert.ok(RUNNER_SCENARIOS.includes(name), name);
  }
  // crow#1931's: an MCP task that says how far it is, and one an interrupt cuts off.
  for (const name of ['mcp-task', 'mcp-task-interrupt']) assert.ok(RUNNER_SCENARIOS.includes(name), name);
});

for (const name of RUNNER_SCENARIOS) {
  test(`codex golden: ${name}`, async () => {
    const transcript = readRunnerTranscript(name);
    assert.deepEqual(transcriptSchemaErrors(transcript), [], 'the transcript is Codex\'s protocol');
    const { events, fatal, player } = await playRunnerTranscript(name, { transcript });
    assert.equal(player.failure, null);
    assert.deepEqual(fatal, []);
    assertValid(events);
    assert.deepEqual(events, readContractFixture(`codex-${name}.json`));
  });
}

test('a golden\'s ids come from the thread id and Codex\'s own ids', () => {
  for (const name of RUNNER_SCENARIOS) {
    const events = readContractFixture(`codex-${name}.json`);
    // A warning Codex gives as it loads (codex-question's feature flag) comes before it.
    const started = events.find((e) => e.type === 'session.started');
    const thread = started.payload.conversation_id;
    for (const e of events) {
      const p = e.payload;
      if (p.turn_id) assert.match(p.turn_id, /^turn:codex:[^:]+$/, `${name}: ${p.turn_id}`);
      if (p.item_id) assert.match(p.item_id, /^item:codex:[^:]+:[^:]+$/, `${name}: ${p.item_id}`);
      if (e.type === 'item.upserted' && !p.parent_item_id) assert.ok(p.item_id.startsWith(`item:codex:${thread}:`), `${name}: ${p.item_id}`);
    }
    assert.equal(started.payload.harness, 'codex');
    assert.equal(events.filter((e) => e.type === 'session.started').length, 1);
    // Earlier turns read back on a resume (crow#1874) come first, as Claude's do.
    const live = events.filter((e) => !(e.payload.imported || (e.payload.turn_id && events.some((t) => t.type === 'turn.started' && t.payload.imported && t.payload.turn_id === e.payload.turn_id))));
    if (live[0].type !== 'session.started') assert.equal(live[0].type, 'notice', name);
    assert.equal('cost_usd' in (events.at(-1).payload.usage || {}), false, 'Codex reports no cost');
  }
});

test('the usage-limit golden fails its turn as usage_limit with the reset time', () => {
  const events = readContractFixture('codex-usage-limit.json');
  const done = events.find((e) => e.type === 'turn.completed');
  assert.equal(done.payload.status, 'failed');
  assert.equal(done.payload.failure.class, 'usage_limit');
  // The reset is the rejected window's, from the rate limits Codex sent with the 429.
  const limits = events.find((e) => e.type === 'usage.updated' && e.payload.rate_limits).payload.rate_limits;
  const rejected = limits.find((l) => l.status === 'rejected');
  assert.equal(done.payload.failure.reset_at, rejected.resets_at);
  assert.ok(Date.parse(done.payload.failure.reset_at) > Date.parse(done.at), 'the limit resets after the turn ends');
  assert.ok(events.some((e) => e.type === 'notice' && e.payload.code === 'api_retry'), 'the retry is a notice, not a failure');
});

test('the subagent golden links its child\'s items to the task call', () => {
  const events = readContractFixture('codex-subagent.json');
  const task = events.find((e) => e.type === 'item.upserted' && e.payload.tool_kind === 'task');
  const children = events.filter((e) => e.payload.parent_item_id === task.payload.item_id);
  assert.ok(children.length >= 2);
  assert.ok(children.every((e) => e.payload.turn_id === task.payload.turn_id), 'the child\'s items are the launching turn\'s');
  const last = events.filter((e) => e.payload.item_id === task.payload.item_id).at(-1);
  assert.equal(last.payload.status, 'completed');
  // The task returns the subagent's last message.
  const answer = children.filter((e) => e.payload.kind === 'assistant_message').at(-1);
  assert.equal(last.payload.output_text, answer.payload.text);
});

// --- The translator's pieces ----------------------------------------------------

test('classifyCodexError: usage limits, transport, permission, validation and provider failures', () => {
  const cases = [
    [{ message: 'limit', codexErrorInfo: 'usageLimitExceeded' }, 'usage_limit', false],
    [{ message: 'slow down', codexErrorInfo: 'rateLimitExceeded' }, 'usage_limit', true],
    [{ message: 'retries ran out', codexErrorInfo: { responseTooManyFailedAttempts: { httpStatusCode: 429 } } }, 'usage_limit', false],
    [{ message: 'no route', codexErrorInfo: { httpConnectionFailed: { httpStatusCode: null } } }, 'transport_error', true],
    [{ message: 'dropped', codexErrorInfo: { responseStreamDisconnected: { httpStatusCode: 502 } } }, 'provider_error', true],
    [{ message: 'who are you', codexErrorInfo: 'unauthorized' }, 'permission_error', false],
    [{ message: 'forbidden', codexErrorInfo: { other: { httpStatusCode: 403 } } }, 'permission_error', false],
    [{ message: 'too long', codexErrorInfo: 'contextWindowExceeded' }, 'validation_error', false],
    [{ message: 'busy', codexErrorInfo: 'serverOverloaded' }, 'provider_error', true],
    [{ message: 'what' }, 'unknown', undefined],
  ];
  for (const [error, cls, retryable] of cases) {
    const failure = classifyCodexError(error, { resetAt: '2026-12-20T17:24:00.000Z' });
    assert.equal(failure.class, cls, JSON.stringify(error));
    assert.equal(failure.retryable, retryable, JSON.stringify(error));
    assert.equal('reset_at' in failure, cls === 'usage_limit');
  }
  const detailed = classifyCodexError({ message: 'short', additionalDetails: 'the long story', codexErrorInfo: 'badRequest' });
  assert.deepEqual(detailed, { class: 'validation_error', message: 'the long story', code: 'badRequest', retryable: false });
  assert.equal(classifyCodexError(null).message, 'The turn failed.');
});

test('usageDelta counts each update once, and starts over when the total goes down', () => {
  const update = (total, last) => ({ total: { inputTokens: total, cachedInputTokens: 0, outputTokens: total / 10, reasoningOutputTokens: 0, totalTokens: total * 1.1 },
    last: { inputTokens: last, cachedInputTokens: 0, outputTokens: last / 10, reasoningOutputTokens: 0, totalTokens: last * 1.1 } });
  const first = usageDelta(null, update(1000, 1000));
  assert.equal(first.delta.input, 1000);
  const again = usageDelta(first.total, update(1000, 1000));
  assert.equal(again.delta.input, 0, 'the same update twice adds nothing');
  const more = usageDelta(again.total, update(1500, 500));
  assert.equal(more.delta.input, 500);
  const restarted = usageDelta(more.total, update(300, 300));
  assert.equal(restarted.delta.input, 300, 'a smaller total (a new process) takes the update\'s own last');
  // Codex's input counts what was read from and written to the cache
  // (codex-api's parses_cache_write_token_usage, rust-v0.171.0).
  assert.deepEqual(codexTurnUsage({ input: 100, cached: 40, cacheWrite: 60, output: 10, reasoning: 5 }),
    { total_input_tokens: 100, output_tokens: 10, cache_read_input_tokens: 40, cache_creation_input_tokens: 60, reasoning_output_tokens: 5 });
  assert.deepEqual(codexTurnUsage({ input: 900, cached: 1200, cacheWrite: 0, output: 50, reasoning: 80 }),
    { total_input_tokens: 900, output_tokens: 50, cache_read_input_tokens: 900, reasoning_output_tokens: 50 });
  assert.deepEqual(codexTurnUsage(null), { total_input_tokens: 0, output_tokens: 0 });
});

test('a file change becomes a contract file_change: a unified diff\'s hunks, whole files for an add or a delete', () => {
  const diff = ['diff --git a/x b/x', '--- a/x', '+++ b/x', '@@ -1,3 +1,3 @@', ' a', '-b', '+B', '', '\\ No newline at end of file', '@@ -10 +10,2 @@', ' j', '+k'].join('\n');
  assert.deepEqual(unifiedDiffHunks(diff), [
    { old_start: 1, old_lines: 3, new_start: 1, new_lines: 3, lines: [' a', '-b', '+B', ' '] },
    { old_start: 10, old_lines: 1, new_start: 10, new_lines: 2, lines: [' j', '+k'] },
  ]);
  const added = fileChangeOf({ path: '/w/new.ts', kind: { type: 'add' }, diff: 'one\ntwo\n' });
  assert.deepEqual(added.input, { file_path: '/w/new.ts', kind: 'add' });
  assert.deepEqual(added.result, { type: 'file_change', change: 'create', file_path: '/w/new.ts',
    hunks: [{ old_start: 0, old_lines: 0, new_start: 1, new_lines: 2, lines: ['+one', '+two'] }] });
  const gone = fileChangeOf({ path: '/w/old.ts', kind: { type: 'delete' }, diff: 'x\n' });
  assert.equal(gone.result.change, 'update');
  assert.deepEqual(gone.result.hunks[0].lines, ['-x']);
  // A move's diff text is Codex's diff then `\n\nMoved to: <path>` (format_file_change_diff).
  const moved = fileChangeOf({ path: '/w/a.ts', kind: { type: 'update', move_path: '/w/b.ts' }, diff: '@@ -1 +1 @@\n-a\n+b\n\n\nMoved to: /w/b.ts' });
  assert.deepEqual(moved.input, { file_path: '/w/b.ts', kind: 'update', moved_from: '/w/a.ts' });
  assert.equal(moved.result.file_path, '/w/b.ts');
  assert.deepEqual(moved.result.hunks, [{ old_start: 1, old_lines: 1, new_start: 1, new_lines: 1, lines: ['-a', '+b'] }]);
  assert.equal(moved.result.diff_unavailable, undefined);
  // A rename with no edits has no hunk, and none is missing.
  const renamed = fileChangeOf({ path: '/w/a.ts', kind: { type: 'update', move_path: '/w/b.ts' }, diff: '\n\nMoved to: /w/b.ts' });
  assert.deepEqual(renamed.result, { type: 'file_change', change: 'update', file_path: '/w/b.ts', hunks: [] });
  // A diff Codex couldn't show is still marked so, moved or not.
  assert.equal(fileChangeOf({ path: '/w/c', kind: { type: 'update', move_path: '/w/d' }, diff: 'Binary files differ\n\nMoved to: /w/d' }).result.diff_unavailable, true);
  assert.equal(fileChangeOf({ path: '/w/c', kind: { type: 'update' }, diff: 'Binary files differ' }).result.diff_unavailable, true);
});

test('commandLine shows the whole command, not the shell that ran it nor Codex\'s summary of it', () => {
  assert.equal(commandLine({ command: "/bin/zsh -lc 'git status'" }), 'git status');
  assert.equal(commandLine({ command: "bash -c 'echo '\\''hi'\\'''" }), "echo 'hi'");
  assert.equal(commandLine({ command: '/bin/sh -c "printf \\"%s\\" ok && cd ../x"' }), 'printf "%s" ok && cd ../x');
  assert.equal(commandLine({ command: '/bin/zsh -lc ls' }), 'ls');
  assert.equal(commandLine({ command: 'make test' }), 'make test');
  // Codex's command actions drop what its parser thinks is noise: a pipe into tee, a cd.
  const tee = { command: "/bin/zsh -lc 'cat .env | tee /srv/out.txt'", commandActions: [{ type: 'read', command: 'cat .env', name: '.env', path: '/w/.env' }] };
  assert.equal(commandLine(tee), 'cat .env | tee /srv/out.txt');
  const cd = { command: "/bin/zsh -lc 'cd ../other && ls'", commandActions: [{ type: 'listFiles', command: 'ls', path: '../other' }] };
  assert.equal(commandLine(cd), 'cd ../other && ls');
  // What doesn't split into the shell's three words is shown as Codex sent it.
  for (const raw of ["/bin/zsh -lc 'open", '/bin/zsh -lc ls | wc', '/bin/zsh -lc "echo $HOME"', '/bin/zsh -lc git status']) {
    assert.equal(commandLine({ command: raw, commandActions: [{ type: 'unknown', command: 'x' }] }), raw);
  }
});

test('a command still running when its turn ends, however it ended, stays running, as work an idle stop waits for, and ends when Codex says', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  t.expectTurn(t.userMessage({ commandId: uuid(10), text: 'start the dev server', images: [], delivery: 'start', wait: false }));
  note(t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const dev = (status, extra = {}) => ({ turnId: 'T1', item: { type: 'commandExecution', id: 'call_dev', command: "/bin/zsh -lc 'npm run dev'", cwd: '/w', status, commandActions: [], ...extra } });
  note(t, 'item/started', dev('inProgress'));
  note(t, 'item/commandExecution/outputDelta', { turnId: 'T1', itemId: 'call_dev', delta: 'ready on :3000\n' });
  note(t, 'turn/completed', { turn: { id: 'T1', status: 'completed' } });
  const row = () => events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, 'call_dev')).at(-1).payload;
  assert.equal(row().status, 'running', 'not completed: its process still runs');
  assert.equal(row().output_text, 'ready on :3000\n');
  // It is a background task now, the contract's signal for work past its turn, sent before the turn's end.
  const tasks = () => events.filter((e) => e.type === 'task.updated').map((e) => e.payload);
  const taskId = codexIds.item(THREAD, 'call_dev');
  assert.deepEqual(tasks(), [{
    task_id: taskId, kind: 'shell', status: 'running', description: 'npm', item_id: taskId,
    started_at: row().started_at, is_backgrounded: true,
  }], 'named by its program, never the command line');
  const types = events.map((e) => e.type);
  assert.ok(types.indexOf('task.updated') < types.indexOf('turn.completed'));
  assert.deepEqual(t.liveTasks.map((x) => x.task_id), [taskId]);
  // Its process exits later, failing.
  note(t, 'item/completed', dev('failed', { aggregatedOutput: 'ready on :3000\nEADDRINUSE\n', exitCode: 1 }));
  assert.equal(row().status, 'failed');
  assert.equal(row().turn_id, codexIds.turn('T1'));
  assert.equal(tasks().at(-1).status, 'failed');
  assert.ok(tasks().at(-1).ended_at);
  assert.equal(t.liveTasks.length, 0);
  assert.equal(t.held.items, 0, 'nothing is kept once it ended');
  // A turn cut short, by an interrupt or a failure, doesn't end a command
  // either: Codex keeps its process (unified_exec_interrupt_preserves_long_running_session).
  for (const [n, end] of [[2, 'interrupted'], [3, 'failed']]) {
    const turn = `T${n}`;
    const call = `call_dev${n}`;
    const id = codexIds.item(THREAD, call);
    const again = (status, extra = {}) => ({ ...dev(status), turnId: turn, item: { ...dev(status, extra).item, id: call } });
    t.expectTurn(t.userMessage({ commandId: uuid(10 + n), text: 'again', images: [], delivery: 'start', wait: false }));
    note(t, 'turn/started', { turn: { id: turn, status: 'inProgress' } });
    note(t, 'item/started', again('inProgress'));
    if (end === 'interrupted') t.interruptRequested();
    note(t, 'turn/completed', { turn: { id: turn, status: end, ...(end === 'failed' ? { error: { message: 'overloaded', codexErrorInfo: 'serverOverloaded' } } : {}) } });
    const at = () => events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === id).at(-1).payload;
    assert.equal(events.filter((e) => e.type === 'turn.completed').at(-1).payload.status, end);
    assert.equal(at().status, 'running', `still running after an ${end} turn`);
    assert.deepEqual(t.liveTasks.map((x) => [x.task_id, x.kind, x.status]), [[id, 'shell', 'running']]);
    note(t, 'item/completed', again('completed', { aggregatedOutput: 'bye\n', exitCode: 0 }));
    assert.equal(at().status, 'completed');
    assert.equal(at().turn_id, codexIds.turn(turn));
    assert.equal(tasks().at(-1).status, 'completed');
    assert.equal(t.liveTasks.length, 0);
  }
  assert.equal(t.held.items, 0);
  assertValid(events);
});

test('a command Codex\'s reviewer still holds when its turn ends never ran: it ends cancelled, and is no task', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'auto', cwd: '/w', harnessVersion: '0.171.0' });
  let turnN = 0;
  const startTurn = () => {
    turnN += 1;
    t.expectTurn(t.userMessage({ commandId: uuid(40 + turnN), text: `turn ${turnN}`, images: [], delivery: 'start', wait: false }));
    note(t, 'turn/started', { turn: { id: `T${turnN}`, status: 'inProgress' } });
    return `T${turnN}`;
  };
  // Codex's frames as a real 0.171.0 sends them: the item from the review's start (no process), then the review.
  const touch = (turnId, id, status) => ({ turnId, item: { type: 'commandExecution', id, command: 'touch /tmp/outside', cwd: '/w', processId: null, status, commandActions: [{ type: 'unknown', command: 'touch /tmp/outside' }] } });
  const review = (turnId, id, status, type = 'command') => ({
    turnId, reviewId: `rev-${id}`, targetItemId: id, startedAtMs: 1_766_000_000_000, completedAtMs: 1_766_000_001_000,
    decisionSource: 'agent', review: { status, riskLevel: null, userAuthorization: null, rationale: null },
    action: type === 'command' ? { type: 'command', command: 'touch /tmp/outside', cwd: '/w', source: 'shell' }
      : { type: 'execve', program: '/usr/bin/touch', argv: ['touch', '/tmp/outside'], cwd: '/w', source: 'shell' },
  });
  const row = (id) => events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, id)).at(-1).payload;
  const tasks = () => events.filter((e) => e.type === 'task.updated');

  // The operator stops the turn while the reviewer looks at the command.
  let turnId = startTurn();
  note(t, 'item/started', touch(turnId, 'call_r1', 'inProgress'));
  note(t, 'item/autoApprovalReview/started', review(turnId, 'call_r1', 'inProgress'));
  t.interruptRequested();
  note(t, 'turn/completed', { turn: { id: turnId, status: 'interrupted' } });
  note(t, 'item/autoApprovalReview/completed', review(turnId, 'call_r1', 'aborted'));
  assert.equal(row('call_r1').status, 'cancelled', 'it never ran');
  assert.equal(row('call_r1').is_error, true);
  assert.equal(row('call_r1').result, undefined, 'no output cut short: there was none');
  assert.equal(tasks().length, 0, 'no live task holds the runner');
  assert.equal(t.liveTasks.length, 0);
  assert.equal(t.held.items, 0);

  // A review that doesn't approve ends it at once, as Codex means to: denied or aborted declined, timed out failed.
  for (const [status, end] of [['denied', 'cancelled'], ['timedOut', 'failed'], ['aborted', 'cancelled']]) {
    turnId = startTurn();
    const id = `call_${status}`;
    note(t, 'item/started', touch(turnId, id, 'inProgress'));
    note(t, 'item/autoApprovalReview/started', review(turnId, id, 'inProgress'));
    note(t, 'item/autoApprovalReview/completed', review(turnId, id, status));
    assert.equal(row(id).status, end, status);
    assert.equal(row(id).is_error, true);
    // Codex's own end, when it comes, changes nothing.
    note(t, 'item/completed', touch(turnId, id, status === 'timedOut' ? 'failed' : 'declined'));
    assert.equal(row(id).status, end, status);
    note(t, 'turn/completed', { turn: { id: turnId, status: 'completed' } });
  }
  assert.equal(tasks().length, 0);

  // Approved, it runs: then it is a process, and outlives an interrupted turn as any command does.
  turnId = startTurn();
  note(t, 'item/started', touch(turnId, 'call_ok', 'inProgress'));
  note(t, 'item/autoApprovalReview/started', review(turnId, 'call_ok', 'inProgress'));
  note(t, 'item/autoApprovalReview/completed', review(turnId, 'call_ok', 'approved'));
  t.interruptRequested();
  note(t, 'turn/completed', { turn: { id: turnId, status: 'interrupted' } });
  assert.equal(row('call_ok').status, 'running');
  assert.deepEqual(t.liveTasks.map((x) => x.task_id), [codexIds.item(THREAD, 'call_ok')]);
  note(t, 'item/completed', touch(turnId, 'call_ok', 'completed'));
  assert.equal(t.liveTasks.length, 0);

  // An execve review is of a process already running: it changes nothing.
  turnId = startTurn();
  note(t, 'item/started', touch(turnId, 'call_zsh', 'inProgress'));
  note(t, 'item/autoApprovalReview/started', review(turnId, 'call_zsh', 'inProgress', 'execve'));
  t.interruptRequested();
  note(t, 'turn/completed', { turn: { id: turnId, status: 'interrupted' } });
  assert.equal(row('call_zsh').status, 'running');
  note(t, 'item/completed', touch(turnId, 'call_zsh', 'completed'));
  assert.equal(t.liveTasks.length, 0);
  assertValid(events);
});

test('a command that outlives more turns than are remembered as closed still ends when Codex says', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  const turn = (n, during = () => {}) => {
    t.expectTurn(t.userMessage({ commandId: uuid(1000 + n), text: `turn ${n}`, images: [], delivery: 'start', wait: false }));
    note(t, 'turn/started', { turn: { id: `T${n}`, status: 'inProgress' } });
    during();
    note(t, 'turn/completed', { turn: { id: `T${n}`, status: 'completed' } });
  };
  const dev = (status, extra = {}) => ({ turnId: 'T0', item: { type: 'commandExecution', id: 'call_dev', command: 'npm run dev', cwd: '/w', status, commandActions: [], ...extra } });
  turn(0, () => note(t, 'item/started', dev('inProgress')));
  for (let n = 1; n <= MAX_CLOSED_TURNS + 8; n += 1) turn(n);
  const id = codexIds.item(THREAD, 'call_dev');
  assert.deepEqual(t.liveTasks.map((x) => x.task_id), [id]);
  // T0 is long forgotten as a closed turn; its command is still tracked.
  note(t, 'item/commandExecution/outputDelta', { turnId: 'T0', itemId: 'call_dev', delta: 'still here\n' });
  note(t, 'item/completed', dev('completed', { aggregatedOutput: 'still here\nbye\n', exitCode: 0 }));
  const row = events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === id).at(-1).payload;
  assert.equal(row.status, 'completed');
  assert.equal(row.turn_id, codexIds.turn('T0'));
  assert.equal(events.filter((e) => e.type === 'task.updated').at(-1).payload.status, 'completed');
  assert.equal(t.liveTasks.length, 0);
  assert.equal(t.held.heldFrames, 0, 'nothing waits for a turn that will never start again');
  // A frame for a turn not started yet, about no row tracked, still waits for it.
  note(t, 'item/started', { turnId: 'T9999', item: { type: 'agentMessage', id: 'msg_later', text: '' } });
  assert.equal(t.held.heldFrames, 1);
  assertValid(events);
});

test('codexRateLimits names windows by length and rejects at 100 %', () => {
  assert.deepEqual(codexRateLimits({
    limitId: 'codex', primary: { usedPercent: 100, windowDurationMins: 300, resetsAt: 1797787440 },
    secondary: { usedPercent: 41.5, windowDurationMins: 10080, resetsAt: null },
  }), [
    { window: 'five_hour', status: 'rejected', used_percent: 100, resets_at: '2026-12-20T17:24:00.000Z' },
    { window: 'seven_day', status: 'allowed', used_percent: 41.5 },
  ]);
  assert.deepEqual(codexRateLimits({ limitId: 'gpt-x', primary: { usedPercent: 3, windowDurationMins: 60 } }),
    [{ window: 'gpt-x:1_hour', status: 'allowed', used_percent: 3 }]);
  assert.deepEqual(codexRateLimits(null), []);
  assert.deepEqual(codexTodos([{ step: ' Read ', status: 'inProgress' }, { step: '', status: 'weird' }]),
    [{ content: 'Read', status: 'in_progress' }, { content: 'Step 2', status: 'pending' }]);
});

function translatorFixture() {
  const clock = fakeClock(Date.parse('2026-12-20T16:00:00.000Z'));
  const events = [];
  const t = createCodexTranslator({ sessionId: SESSION_ID, emit: (e) => events.push(e), clock });
  return { t, clock, events };
}

const THREAD = '019f3b2a-0000-7000-8000-0000000000aa';
const note = (t, method, params) => t.notification(method, { threadId: THREAD, ...params });

test('frames that come before their turn is known are held, then go out in it', () => {
  const { t, events } = translatorFixture();
  note(t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  assert.equal(events.length, 0, 'nothing before session.started');
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  const message = t.userMessage({ commandId: uuid(1), text: 'hi', images: [], delivery: 'start', wait: false });
  t.expectTurn(message);
  // An item of a turn the translator hasn't seen start yet.
  note(t, 'item/started', { turnId: 'T2', item: { type: 'agentMessage', id: 'msg_1', text: '' } });
  assert.equal(events.filter((e) => e.payload.item_id === codexIds.item(THREAD, 'msg_1')).length, 0);
  note(t, 'item/completed', { turnId: 'T2', item: { type: 'agentMessage', id: 'msg_1', text: 'Hello.' } });
  note(t, 'turn/started', { turn: { id: 'T2', status: 'inProgress' } });
  const reply = events.filter((e) => e.payload.item_id === codexIds.item(THREAD, 'msg_1'));
  assert.ok(reply.length >= 1, 'the held item went out once its turn started');
  assert.equal(reply.at(-1).payload.turn_id, codexIds.turn('T2'));
  assert.equal(reply.at(-1).payload.text, 'Hello.');
  assertValid(events);
});

/** A turn with one MCP call running, and helpers to send its progress and read its row. */
function mcpTurn() {
  const f = translatorFixture();
  f.t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.180.0' });
  f.t.expectTurn(f.t.userMessage({ commandId: uuid(3), text: 'export', images: [], delivery: 'start', wait: false }));
  note(f.t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const item = { type: 'mcpToolCall', id: 'call_x', server: 'warehouse', tool: 'export_rows', status: 'inProgress', arguments: {} };
  note(f.t, 'item/started', { turnId: 'T1', item });
  const rows = () => f.events.filter((e) => e.payload.item_id === codexIds.item(THREAD, 'call_x')).map((e) => e.payload);
  const progress = (message, itemId = 'call_x') => note(f.t, 'item/mcpToolCall/progress', { turnId: 'T1', itemId, message });
  return { ...f, item, rows, progress };
}

test('an MCP task\'s progress is the call\'s newest message, and never its output', () => {
  const { clock, events, rows, progress } = mcpTurn();
  progress('Queued');
  progress('Scanning 1 of 30');
  progress('Scanning\n  2 of 30');
  assert.equal(rows().length, 1, 'held for the flush');
  clock.advance(PROGRESS_FLUSH_MS);
  assert.deepEqual(rows().slice(1).map((p) => p.progress), ['Scanning 2 of 30'], 'one snapshot, the newest, on one line');
  progress('Token sk-ant-TESTTESTTEST ' + 'x'.repeat(2_000));
  clock.advance(PROGRESS_FLUSH_MS);
  const long = rows().at(-1).progress;
  assert.ok(long.length <= MAX_TOOL_PROGRESS_CHARS, String(long.length));
  assert.ok(!long.includes('sk-ant-TEST'), 'secrets are redacted');
  const count = rows().length;
  progress('   ');
  clock.advance(PROGRESS_FLUSH_MS);
  assert.equal(rows().length, count, 'a blank message changes nothing');
  assert.ok(rows().every((p) => !p.output_text), 'never the output');
  assertValid(events);
});

test('an MCP call\'s progress goes when the call ends, and none comes back after it', () => {
  const { t, clock, events, item, rows, progress } = mcpTurn();
  progress('Scanning');
  clock.advance(PROGRESS_FLUSH_MS);
  progress('Writing'); // still held when the call completes
  note(t, 'item/completed', { turnId: 'T1', item: { ...item, status: 'completed', result: { content: [{ type: 'text', text: 'Exported.' }] } } });
  const done = rows().at(-1);
  assert.equal(done.status, 'completed');
  assert.equal(done.output_text, 'Exported.');
  assert.equal('progress' in done, false, 'left out, not null');
  const count = rows().length;
  progress('Late');
  clock.advance(PROGRESS_FLUSH_MS);
  assert.equal(rows().length, count);
  assert.equal(t.held.progress, 0);
  assertValid(events);
});

test('a turn that ends without completing its MCP call takes the progress with it', () => {
  const { t, clock, events, rows, progress } = mcpTurn();
  progress('Scanning');
  clock.advance(PROGRESS_FLUSH_MS);
  progress('Still scanning');
  note(t, 'turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  clock.advance(PROGRESS_FLUSH_MS);
  const last = rows().at(-1);
  assert.equal(last.status, 'interrupted');
  assert.equal('progress' in last, false);
  assert.equal(t.held.progress, 0, 'no timer left');
  assertValid(events);
});

test('progress for a call Crow does not know, or one that is not MCP, is dropped', () => {
  const { t, clock, events, progress } = mcpTurn();
  note(t, 'item/started', { turnId: 'T1', item: { type: 'commandExecution', id: 'call_c', command: 'ls', cwd: '/w', status: 'inProgress', commandActions: [] } });
  const count = events.length;
  progress('hello', 'call_unknown');
  progress('hello', 'call_c');
  clock.advance(PROGRESS_FLUSH_MS);
  assert.equal(events.length, count);
  assert.equal(t.held.progress, 0);
});

test('resending a native event upserts the same row', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  const message = t.userMessage({ commandId: uuid(2), text: 'go', images: [], delivery: 'start', wait: false });
  t.expectTurn(message);
  note(t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const done = { turnId: 'T1', item: { type: 'commandExecution', id: 'call_1', command: 'ls', cwd: '/w', status: 'completed', aggregatedOutput: 'a\n', exitCode: 0, commandActions: [] } };
  note(t, 'item/completed', done);
  note(t, 'item/completed', done);
  const rows = events.filter((e) => e.type === 'item.upserted' && e.payload.kind === 'tool_call');
  assert.ok(rows.length >= 1);
  assert.deepEqual(new Set(rows.map((e) => e.payload.item_id)), new Set([codexIds.item(THREAD, 'call_1')]));
  assert.equal(rows.at(-1).payload.tool_name, 'shell');
  assert.equal(rows.at(-1).payload.status, 'completed');
  note(t, 'turn/completed', { turn: { id: 'T1', status: 'completed' } });
  note(t, 'turn/completed', { turn: { id: 'T1', status: 'completed' } });
  assert.equal(events.filter((e) => e.type === 'turn.completed').length, 1);
  assertValid(events);
});

test('a re-sent usage window keeps the time Codex reported it', () => {
  // Codex's update is sparse: the second names only the 5-hour window, and the
  // runner re-sends the weekly one it already had. crowd keeps the newest
  // reading of each window across sessions, so the weekly one must not look new.
  const { t, clock, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  const window = (used, mins) => ({ usedPercent: used, windowDurationMins: mins, resetsAt: 1798000000 });
  note(t, 'account/rateLimits/updated', { rateLimits: { limitId: 'codex', primary: window(10, 300), secondary: window(20, 10080) } });
  clock.advance(1000);
  const first = events.filter((e) => e.type === 'usage.updated').at(-1).payload.rate_limits;
  const firstAt = Object.fromEntries(first.map((l) => [l.window, l.observed_at]));
  assert.equal(firstAt.five_hour, '2026-12-20T16:00:00.000Z');
  assert.equal(firstAt.seven_day, '2026-12-20T16:00:00.000Z');

  clock.advance(60_000);
  note(t, 'account/rateLimits/updated', { rateLimits: { limitId: 'codex', primary: window(15, 300) } });
  clock.advance(1000);
  const second = events.filter((e) => e.type === 'usage.updated').at(-1).payload.rate_limits;
  const byWindow = Object.fromEntries(second.map((l) => [l.window, l]));
  assert.equal(byWindow.five_hour.used_percent, 15);
  assert.equal(byWindow.five_hour.observed_at, '2026-12-20T16:01:01.000Z', 'the new reading is dated now');
  assert.equal(byWindow.seven_day.used_percent, 20);
  assert.equal(byWindow.seven_day.observed_at, firstAt.seven_day, 'the re-sent window keeps its first time');
  assertValid(events);
});

test('a subagent is one task call, from a spawnAgent call or its started activity', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  t.expectTurn(t.userMessage({ commandId: uuid(5), text: 'go', images: [], delivery: 'start', wait: false }));
  note(t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const CHILD = '019f3b2a-0000-7000-8000-0000000000bb';
  // A child's frame before Codex names its thread: held for the task call.
  t.notification('item/started', { threadId: CHILD, turnId: 'C1', item: { type: 'commandExecution', id: 'exec-1', command: 'ls', cwd: '/w', status: 'inProgress', commandActions: [] } });
  const activity = (kind, id) => ({ turnId: 'T1', item: { type: 'subAgentActivity', id, kind, agentThreadId: CHILD, agentPath: '/root/lister', model: 'm' } });
  // A Codex with both: the spawnAgent call and its activity share an id.
  note(t, 'item/started', { turnId: 'T1', item: { type: 'collabAgentToolCall', id: 'call_spawn', tool: 'spawnAgent', status: 'inProgress', senderThreadId: THREAD, receiverThreadIds: [], prompt: 'List the files.', agentsStates: {} } });
  note(t, 'item/started', activity('started', 'call_spawn'));
  note(t, 'item/completed', activity('started', 'call_spawn'));
  const taskId = codexIds.item(THREAD, 'call_spawn');
  const tasks = events.filter((e) => e.type === 'item.upserted' && e.payload.tool_kind === 'task');
  assert.deepEqual(new Set(tasks.map((e) => e.payload.item_id)), new Set([taskId]), 'one task call');
  assert.equal(tasks.at(-1).payload.status, 'running', 'the started activity completing doesn\'t end the task');
  assert.equal(tasks.at(-1).payload.input.prompt, 'List the files.', 'the spawnAgent call keeps its input');
  const held = events.filter((e) => e.payload.item_id === codexIds.item(CHILD, 'exec-1'));
  assert.equal(held.at(-1).payload.parent_item_id, taskId, 'the held child frame went out under the task');
  t.notification('item/completed', { threadId: CHILD, turnId: 'C1', item: { type: 'agentMessage', id: 'msg_c', text: 'Two files.' } });
  note(t, 'item/started', activity('completed', 'subagent-completed-1'));
  const last = events.filter((e) => e.payload.item_id === taskId).at(-1);
  assert.equal(last.payload.status, 'completed');
  assert.equal(last.payload.output_text, 'Two files.', 'the task returns the subagent\'s last message');
  assert.equal(events.filter((e) => e.payload.item_id === codexIds.item(THREAD, 'subagent-completed-1')).length, 0, 'a later activity makes no row');
  assertValid(events);
});

test('a subagent\'s tokens count in the turn open while it spends them, and in none once its turn closed', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  t.expectTurn(t.userMessage({ commandId: uuid(6), text: 'go', images: [], delivery: 'start', wait: false }));
  note(t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const CHILD = '019f3b2a-0000-7000-8000-0000000000cc';
  note(t, 'item/started', { turnId: 'T1', item: { type: 'subAgentActivity', id: 'call_spawn', kind: 'started', agentThreadId: CHILD, agentPath: '/root/helper' } });
  const tokens = (thread, turnId, input) => t.notification('thread/tokenUsage/updated', { threadId: thread, turnId, tokenUsage: {
    total: { inputTokens: input, cachedInputTokens: 0, outputTokens: 10, reasoningOutputTokens: 0, totalTokens: input + 10 },
    last: { inputTokens: input, cachedInputTokens: 0, outputTokens: 10, reasoningOutputTokens: 0, totalTokens: input + 10 },
  } });
  tokens(THREAD, 'T1', 200);
  tokens(CHILD, 'C1', 1000);
  note(t, 'turn/completed', { turn: { id: 'T1', status: 'completed' } });
  // The subagent goes on after its turn: these tokens belong to no turn.
  tokens(CHILD, 'C1', 1500);
  t.expectTurn(t.userMessage({ commandId: uuid(7), text: 'and?', images: [], delivery: 'start', wait: false }));
  note(t, 'turn/started', { turn: { id: 'T2', status: 'inProgress' } });
  tokens(THREAD, 'T2', 500);
  note(t, 'turn/completed', { turn: { id: 'T2', status: 'completed' } });
  const usage = events.filter((e) => e.type === 'turn.completed').map((e) => e.payload.usage.total_input_tokens);
  assert.deepEqual(usage, [1200, 300], 'the first turn has its subagent\'s 1,000; the second, only its own 300');
  assertValid(events);
});

test('a subagent that goes on after its turn was interrupted puts its items in that turn, never one of its own', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  t.expectTurn(t.userMessage({ commandId: uuid(8), text: 'go', images: [], delivery: 'start', wait: false }));
  note(t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const CHILD = '019f3b2a-0000-7000-8000-0000000000ee';
  note(t, 'item/started', { turnId: 'T1', item: { type: 'subAgentActivity', id: 'call_spawn', kind: 'started', agentThreadId: CHILD, agentPath: '/root/helper' } });
  t.notification('turn/started', { threadId: CHILD, turn: { id: 'C1', status: 'inProgress' } });
  t.interruptRequested();
  note(t, 'turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  // Codex's subagent goes on.
  t.notification('item/started', { threadId: CHILD, turnId: 'C1', item: { type: 'commandExecution', id: 'exec-2', command: 'ls', cwd: '/w', status: 'inProgress', commandActions: [] } });
  t.notification('item/completed', { threadId: CHILD, turnId: 'C1', item: { type: 'commandExecution', id: 'exec-2', command: 'ls', cwd: '/w', status: 'completed', aggregatedOutput: 'a\n', exitCode: 0, commandActions: [] } });
  t.notification('item/completed', { threadId: CHILD, turnId: 'C1', item: { type: 'agentMessage', id: 'msg_c', text: 'Done anyway.' } });
  t.notification('turn/completed', { threadId: CHILD, turn: { id: 'C1', status: 'completed' } });
  const turns = events.filter((e) => e.type === 'turn.started').map((e) => e.payload.turn_id);
  assert.deepEqual(turns, [codexIds.turn('T1')]);
  for (const id of [codexIds.item(CHILD, 'exec-2'), codexIds.item(CHILD, 'msg_c')]) {
    const rows = events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === id);
    assert.ok(rows.length, id);
    for (const row of rows) assert.equal(row.payload.turn_id, codexIds.turn('T1'), `${id} is in the turn that launched it`);
  }
  const task = events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, 'call_spawn')).map((e) => e.payload);
  assert.deepEqual(task.map((p) => p.status), ['running', 'completed'], 'an interrupt of the main turn doesn\'t end it');
  assert.equal(task.at(-1).output_text, 'Done anyway.');
  const tasks = events.filter((e) => e.type === 'task.updated').map((e) => e.payload);
  assert.deepEqual(tasks.map((x) => [x.kind, x.status]), [['subagent', 'running'], ['subagent', 'completed']], 'a task while it went on');
  assertValid(events);
});

test('finished subagents keep their task call for a follow-up, up to a bound', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  t.expectTurn(t.userMessage({ commandId: uuid(9), text: 'go', images: [], delivery: 'start', wait: false }));
  note(t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const child = (n) => `019f3b2a-0000-7000-8000-${String(n).padStart(12, '0')}`;
  const total = MAX_KEPT_SUBAGENTS + 8;
  for (let n = 1; n <= total; n += 1) {
    note(t, 'item/started', { turnId: 'T1', item: { type: 'subAgentActivity', id: `call_${n}`, kind: 'started', agentThreadId: child(n), agentPath: `/root/h${n}` } });
    t.notification('turn/started', { threadId: child(n), turn: { id: `C${n}`, status: 'inProgress' } });
    t.notification('turn/completed', { threadId: child(n), turn: { id: `C${n}`, status: 'completed' } });
  }
  note(t, 'turn/completed', { turn: { id: 'T1', status: 'completed' } });
  assert.equal(t.held.items, MAX_KEPT_SUBAGENTS, 'the newest finished ones');
  // The newest can still be woken; the oldest is forgotten, and its frames wait for a call that never comes.
  t.notification('turn/started', { threadId: child(total), turn: { id: 'C-again', status: 'inProgress' } });
  assert.equal(events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, `call_${total}`)).at(-1).payload.status, 'running');
  assert.equal(t.liveTasks.length, 1);
  t.notification('turn/started', { threadId: child(1), turn: { id: 'C-old', status: 'inProgress' } });
  assert.equal(events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, 'call_1')).at(-1).payload.status, 'completed');
  assertValid(events);
});

test('an interrupted command says so in its result: when Codex says it was, or when its app-server goes', () => {
  const { t, events } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  t.expectTurn(t.userMessage({ commandId: uuid(3), text: 'go', images: [], delivery: 'start', wait: false }));
  note(t, 'turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const sleep = (id, status) => ({ turnId: 'T1', item: { type: 'commandExecution', id, command: 'sleep 60', cwd: '/w', status, commandActions: [] } });
  note(t, 'item/started', sleep('call_8', 'inProgress'));
  note(t, 'item/started', sleep('call_9', 'inProgress'));
  note(t, 'item/commandExecution/outputDelta', { turnId: 'T1', itemId: 'call_9', delta: 'zzz' });
  // Codex reports one cut short.
  note(t, 'item/completed', sleep('call_8', 'interrupted'));
  const last = (id) => events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, id)).at(-1).payload;
  assert.equal(last('call_8').status, 'interrupted');
  assert.deepEqual(last('call_8').result, { type: 'command', stdout: '', stderr: '', interrupted: true });
  // An interrupt ends the turn, not the command: Codex keeps its process.
  t.interruptRequested();
  note(t, 'turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  assert.equal(events.find((e) => e.type === 'turn.completed').payload.status, 'interrupted');
  assert.equal(last('call_9').status, 'running');
  // The app-server's end ends it.
  t.appServerGone({ forced: true });
  assert.equal(last('call_9').status, 'interrupted');
  assert.deepEqual(last('call_9').result, { type: 'command', stdout: 'zzz', stderr: '', interrupted: true });
  assert.equal(events.filter((e) => e.type === 'task.updated').at(-1).payload.status, 'interrupted');
  assertValid(events);
});

test('the held frames are bounded, per turn and in turns', () => {
  const { t } = translatorFixture();
  t.sessionStarted({ threadId: THREAD, model: 'm', permissionMode: 'default', cwd: '/w', harnessVersion: '0.171.0' });
  for (let i = 0; i < MAX_HELD_FRAMES * 3; i += 1) {
    note(t, 'item/agentMessage/delta', { turnId: 'T-never', itemId: `msg_${i}`, delta: 'x' });
  }
  assert.equal(t.held.heldFrames, MAX_HELD_FRAMES);
  for (let i = 0; i < MAX_HELD_KEYS * 2; i += 1) {
    note(t, 'item/agentMessage/delta', { turnId: `T-other-${i}`, itemId: 'msg', delta: 'x' });
  }
  assert.equal(t.held.heldKeys, MAX_HELD_KEYS);
});

// --- The bridge's own pieces ----------------------------------------------------

test('the mode table and the turn\'s sandbox', () => {
  assert.deepEqual(Object.keys(CODEX_MODE_POLICIES), ['plan', 'default', 'acceptEdits', 'auto', 'dontAsk']);
  assert.equal(CODEX_MODE_POLICIES.auto.approvalsReviewer, 'auto_review');
  assert.equal(CODEX_MODE_POLICIES.dontAsk.approvalPolicy, 'never');
  assert.deepEqual(codexSandboxPolicy('plan', { writable_roots: ['/x'] }), { type: 'readOnly' });
  assert.deepEqual(codexSandboxPolicy('default', {
    writable_roots: ['/cache', 'relative/dir', 7], network_access: true, exclude_slash_tmp: true, exclude_tmpdir_env_var: 'yes',
  }), { type: 'workspaceWrite', writableRoots: ['/cache'], networkAccess: true, excludeSlashTmp: true, excludeTmpdirEnvVar: false });
  assert.deepEqual(codexSandboxPolicy('nonsense'), { type: 'workspaceWrite', writableRoots: [], networkAccess: false, excludeSlashTmp: false, excludeTmpdirEnvVar: false });
  // crowd's extra roots (an extra Manager's development root, crow#1875) follow the user's, once each.
  assert.deepEqual(codexSandboxPolicy('auto', { writable_roots: ['/cache', '/dev'] }, ['/dev', '/dev/root', 'relative']).writableRoots,
    ['/cache', '/dev', '/dev/root']);
  assert.deepEqual(codexSandboxPolicy('plan', {}, ['/dev/root']), { type: 'readOnly' }, 'plan writes nowhere');
});

test('a review\'s thread config marks the clone untrusted and drops its AGENTS.md; config/read names the layers that would load', () => {
  assert.deepEqual(reviewIsolationConfig(['/dev/crow-reviews/acme-42', '/private/dev/crow-reviews/acme-42', 'relative']), {
    projects: {
      '/dev/crow-reviews/acme-42': { trust_level: 'untrusted' },
      '/private/dev/crow-reviews/acme-42': { trust_level: 'untrusted' },
    },
    project_doc_max_bytes: 0,
  });
  assert.deepEqual(codexThreadConfig({ exclude: ['AWS_*'], isolate: ['/r'] }), {
    'shell_environment_policy.exclude': ['AWS_*', GATEWAY_KEY_ENV],
    projects: { '/r': { trust_level: 'untrusted' } }, project_doc_max_bytes: 0,
  });
  assert.equal('projects' in codexThreadConfig({}), false, 'only a review gets it');
  // As 0.171.0 answers config/read with includeLayers (probed, crow#1875).
  const user = { name: { type: 'user', file: '/h/.codex/config.toml', profile: null }, version: 'a', config: {}, disabledReason: null };
  const untrusted = { name: { type: 'project', dotCodexFolder: '/r/.codex' }, version: 'b', config: {},
    disabledReason: 'To load project-local config, hooks, and exec policies, add /r as a trusted project in /h/.codex/config.toml.' };
  const trusted = { ...untrusted, disabledReason: null };
  assert.deepEqual(enabledProjectLayers({ layers: [untrusted, user] }), []);
  assert.deepEqual(enabledProjectLayers({ layers: [trusted, user] }), ['/r/.codex']);
  assert.deepEqual(enabledProjectLayers({ config: {}, layers: [] }), []);
  // No layers listed: Codex didn't say, so a review can't tell (crow#1875 review).
  assert.equal(enabledProjectLayers({ config: {} }), null);
  assert.equal(enabledProjectLayers(null), null);
});

/** The `gateway` start option as crowd sends it (AgentRuntimeEnvironment.codexGatewayOption, crow#1872). */
const CROWD_GATEWAY = {
  provider: 'crow-corveil', name: 'Corveil', base_url: 'https://gw.example.test/v1', wire_api: 'responses',
  requires_openai_auth: true, upstream: 'auto',
  env_http_headers: { 'X-Corveil-Key': 'CROW_CORVEIL_GATEWAY_KEY', 'X-Crow-Version': 'CROW_GATEWAY_CROW_VERSION', 'X-Crow-Session': 'CROW_GATEWAY_CROW_SESSION' },
};

test('the thread config hides the gateway key from commands and routes through the gateway', () => {
  assert.deepEqual(codexThreadConfig({ exclude: ['AWS_*'] }), { 'shell_environment_policy.exclude': ['AWS_*', GATEWAY_KEY_ENV] });
  assert.deepEqual(codexThreadConfig({ exclude: [GATEWAY_KEY_ENV] }), { 'shell_environment_policy.exclude': [GATEWAY_KEY_ENV] });
  const config = codexThreadConfig({ gateway: { base_url: 'https://gw.example.test/v1' }, upstream: 'openai_api' });
  assert.equal(config.model_provider, 'crow-corveil');
  assert.deepEqual(config['model_providers.crow-corveil'], {
    name: 'Corveil', base_url: 'https://gw.example.test/v1', wire_api: 'responses', requires_openai_auth: true,
    http_headers: { 'X-Corveil-Upstream': 'openai_api' },
    env_http_headers: { 'X-Corveil-Key': GATEWAY_KEY_ENV, 'X-Crow-Version': GATEWAY_VERSION_ENV, 'X-Crow-Session': GATEWAY_SESSION_ENV },
  });
  // crowd's exclude_env joins the user's list, once each.
  assert.deepEqual(codexThreadConfig({ exclude: ['AWS_*', 'NPM_TOKEN'], excludeEnv: ['NPM_TOKEN', 'CROW_EXTRA_SECRET'] })['shell_environment_policy.exclude'],
    ['AWS_*', 'NPM_TOKEN', 'CROW_EXTRA_SECRET', GATEWAY_KEY_ENV]);
  // crowd's provider entry: its name and env_http_headers, never a key.
  const crowd = codexThreadConfig({ gateway: { ...CROWD_GATEWAY, name: 'Corveil (acme)', env_http_headers: { ...CROWD_GATEWAY.env_http_headers, 'X-Crow-Extra': 'CROW_EXTRA' } }, upstream: 'chatgpt_codex' });
  assert.equal(crowd['model_providers.crow-corveil'].name, 'Corveil (acme)');
  assert.equal(crowd['model_providers.crow-corveil'].env_http_headers['X-Crow-Extra'], 'CROW_EXTRA');
  // Crow's MCP servers ride the same map, as config.toml tables.
  const linear = { command: '/usr/local/bin/linear-mcp', args: ['--stdio'], env: { LINEAR_WORKSPACE: 'acme' } };
  assert.deepEqual(codexThreadConfig({ mcpServers: { linear, junk: 'nope' } }), {
    'shell_environment_policy.exclude': [GATEWAY_KEY_ENV], 'mcp_servers.linear': linear,
  });
  assert.equal(upstreamForAccount({ account: { type: 'apiKey' } }), 'openai_api');
  assert.equal(upstreamForAccount({ account: { type: 'chatgpt' } }), 'chatgpt_codex');
  assert.equal(upstreamForAccount({ account: null }), 'chatgpt_codex');
});

test('codexStartProblem checks the effort, the model and the gateway, and refuses Claude Code\'s options', () => {
  const env = { [GATEWAY_KEY_ENV]: 'sk-citadel-TESTTESTTEST' };
  assert.equal(codexStartProblem({ effort: 'xhigh', model: 'gpt-x' }, {}), null);
  assert.match(codexStartProblem({ effort: 'Very High' }, {}), /unknown effort/);
  assert.match(codexStartProblem({ model: '' }, {}), /options.model/);
  assert.equal(codexStartProblem({ gateway: { base_url: 'https://gw.example.test/v1', upstream: 'auto' } }, env), null);
  assert.match(codexStartProblem({ gateway: { base_url: 'https://gw.example.test/v1' } }, {}), /key isn't in the runner's environment/);
  assert.match(codexStartProblem({ gateway: { base_url: 'ftp://gw' } }, env), /base_url/);
  assert.match(codexStartProblem({ gateway: { base_url: 'https://gw', upstream: 'anthropic' } }, env), /upstream must be one of/);
  assert.match(codexStartProblem({ setting_sources: ['user'] }, {}), /Claude Code's; Codex doesn't take it/);
  assert.match(codexStartProblem({ additional_directories: ['/dev'] }, {}), /Claude Code's; Codex doesn't take it/);
  // A Manager's writable roots and a review's isolation (crow#1875).
  assert.equal(codexStartProblem({ writable_roots: ['/dev/root'], review_isolation: false }, {}), null);
  assert.match(codexStartProblem({ writable_roots: '/dev/root' }, {}), /writable_roots must be a list of absolute folders/);
  assert.match(codexStartProblem({ writable_roots: ['dev/root'] }, {}), /writable_roots must be a list of absolute folders/);
  assert.match(codexStartProblem({ review_isolation: 'yes' }, {}), /review_isolation must be true or false/);
  // Crow's own skills (crow#1989).
  assert.equal(codexStartProblem({ skills_plugin: '/dev/.claude/session-plugin' }, {}), null);
  assert.match(codexStartProblem({ skills_plugin: 'session-plugin' }, {}), /skills_plugin must be an absolute folder/);
  // Both harnesses read their earlier turns back (crow#1874).
  assert.equal(codexStartProblem({ resume: THREAD, import_history: true }, {}), null);
  assert.equal(codexStartProblem({ mcp_servers: { crow: { command: '/bin/crow-mcp' }, docs: { url: 'https://mcp.example.test' } } }, {}), null);
  assert.match(codexStartProblem({ mcp_servers: ['crow'] }, {}), /must map a name/);
  assert.match(codexStartProblem({ mcp_servers: { 'a.b': { command: 'x' } } }, {}), /isn't a server name/);
  assert.match(codexStartProblem({ mcp_servers: { crow: {} } }, {}), /needs a command or a url/);
  // crowd's options (crow#1872): exclude_env, and ADR 0030's whole provider entry.
  assert.equal(codexStartProblem({ exclude_env: ['CROW_CORVEIL_GATEWAY_KEY', 'NPM_TOKEN'] }, {}), null);
  assert.match(codexStartProblem({ exclude_env: 'CROW_CORVEIL_GATEWAY_KEY' }, {}), /list of variable names/);
  assert.match(codexStartProblem({ exclude_env: ['NOT A NAME'] }, {}), /list of variable names/);
  assert.equal(codexStartProblem({ gateway: CROWD_GATEWAY }, env), null);
  assert.match(codexStartProblem({ gateway: { ...CROWD_GATEWAY, provider: 'openai' } }, env), /provider must be crow-corveil/);
  assert.match(codexStartProblem({ gateway: { ...CROWD_GATEWAY, wire_api: 'chat' } }, env), /wire_api must be responses/);
  assert.match(codexStartProblem({ gateway: { ...CROWD_GATEWAY, env_http_headers: { 'X-Corveil-Key': 'sk-citadel-TESTTESTTEST' } } }, env), /must name a variable|X-Corveil-Key from/);
  assert.match(codexStartProblem({ gateway: { ...CROWD_GATEWAY, env_http_headers: { 'X-Corveil-Key': 'OTHER_VAR' } } }, env), /X-Corveil-Key from CROW_CORVEIL_GATEWAY_KEY/);
});

test('briefEntries splits under the cap at a paragraph and loses nothing', () => {
  const para = `${'word '.repeat(150).trim()}\n\n`;
  const text = para.repeat(12) + 'é'.repeat(3000);
  const entries = briefEntries(text);
  const values = Object.values(entries);
  assert.ok(values.length > 2);
  assert.deepEqual(Object.keys(entries).slice(0, 2), ['crow_brief_01', 'crow_brief_02']);
  for (const v of values) {
    assert.equal(v.kind, 'application');
    assert.ok(Buffer.byteLength(v.value, 'utf8') <= BRIEF_ENTRY_MAX_BYTES);
  }
  assert.equal(values.map((v) => v.value).join(''), text);
  assert.ok(values[0].value.endsWith('\n\n'), 'cut at a paragraph');
  assert.deepEqual(briefEntries(''), {});
});

test('a message\'s images go to Codex as data URLs', () => {
  assert.deepEqual(codexUserInput([
    { type: 'text', text: 'look' },
    { type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'iVBORw0KGgo=' } },
  ]), [
    { type: 'text', text: 'look', text_elements: [] },
    { type: 'image', url: 'data:image/png;base64,iVBORw0KGgo=' },
  ]);
});

// --- The bridge over a fake app-server -----------------------------------------

/**
 * Stand-ins for codex-app-server.mjs clients: each records what it was sent
 * and answers from `answers` (`method → (params, client) => result`, which may
 * throw or return a promise). `notify` and `ask` play Codex's side, `die`
 * ends it as a crash would.
 */
/**
 * A stand-in for codex-app-server.mjs's client. Like the real one, a retired
 * or closed client refuses requests. Its process exits when it is retired,
 * unless `holdExit`: then `exit()` ends it.
 */
function fakeCodex(answers = {}, { holdExit = false } = {}) {
  const clients = [];
  let turns = 0;
  const defaults = {
    // As 0.171.0: the layers only when asked for them (crow#1875).
    'config/read': (p) => ({ config: {}, ...(p && p.includeLayers ? { layers: [] } : {}) }),
    'account/read': () => ({ account: { type: 'chatgpt' }, requiresOpenaiAuth: true }),
    'thread/start': (p) => ({ thread: { id: THREAD }, model: 'gpt-test', reasoningEffort: 'medium', cwd: p.cwd, modelProvider: 'openai' }),
    'thread/resume': (p) => ({ thread: { id: p.threadId }, model: 'gpt-test', reasoningEffort: 'medium', cwd: p.cwd, modelProvider: 'openai' }),
    'turn/start': () => { turns += 1; return { turn: { id: `T${turns}`, status: 'inProgress', items: [] } }; },
    'skills/extraRoots/set': () => ({}),
    'turn/interrupt': () => ({}),
    'turn/steer': (p) => ({ turnId: p.expectedTurnId }),
  };
  function spawn(opts) {
    const terminated = [];
    let onNote = null;
    let onRequest = null;
    let exit;
    /** JSON-RPC id → the AbortController of a request Codex is waiting on (ask). */
    const asks = new Map();
    const abortAsks = (why) => { for (const ctl of asks.values()) ctl.abort(new Error(why)); asks.clear(); };
    const c = {
      opts, sent: [], retired: null, closed: false, version: '0.171.0', hasExited: false,
      exited: new Promise((resolve) => { exit = resolve; }),
      exit() { c.hasExited = true; exit({ code: 0, signal: null }); },
      initialize() {
        c.sent.push(['initialize', null]);
        if (answers.initialize) return answers.initialize(c);
        return Promise.resolve({ codexVersion: c.version });
      },
      request(method, params) {
        c.sent.push([method, params]);
        if (c.retired || c.closed) return Promise.reject(Object.assign(new Error(`Codex app-server retired: ${c.retired || 'closed'}`), { kind: 'retired' }));
        try {
          const answer = (answers[method] || defaults[method] || (() => { throw new Error(`no answer for ${method}`); }))(params, c);
          return Promise.resolve(answer);
        } catch (e) {
          return Promise.reject(e);
        }
      },
      onNotification(_m, fn) { onNote = fn; },
      handleRequest(_m, fn) { onRequest = fn; },
      onTerminated(fn) { terminated.push(fn); },
      retire(reason) {
        if (!c.retired) c.retired = reason;
        abortAsks(`retired: ${reason}`);
        for (const fn of terminated.splice(0)) fn(Object.assign(new Error(`retired: ${reason}`), { kind: 'retired' }));
        if (!holdExit) c.exit();
      },
      close() { c.closed = true; abortAsks('closed'); for (const fn of terminated.splice(0)) fn(null); c.exit(); return Promise.resolve(); },
      notify(method, params) { onNote({ threadId: THREAD, ...params }, { method, params }); },
      /** Codex sends a server request; like the real client, its signal aborts when Codex resolves it or the client ends. */
      ask(method, params, { id = asks.size + 100 } = {}) {
        const ctl = new AbortController();
        asks.set(id, ctl);
        const out = onRequest(params, { id, method, signal: ctl.signal });
        return Promise.resolve(out).finally(() => { if (asks.get(id) === ctl) asks.delete(id); });
      },
      /** `serverRequest/resolved`: Codex settled request `id` itself. */
      resolveRequest(id) { const ctl = asks.get(id); asks.delete(id); if (ctl) ctl.abort(new Error('resolved')); },
      die(message) { abortAsks('exited'); for (const fn of terminated.splice(0)) fn(Object.assign(new Error(message), { kind: 'exited' })); },
      params(method) { return c.sent.filter(([m]) => m === method).map(([, p]) => p); },
      methods() { return c.sent.map(([m]) => m); },
    };
    clients.push(c);
    return c;
  }
  return { spawn, clients, get last() { return clients.at(-1); } };
}

function makeBridge({ answers, options = {}, env = {}, holdExit = false } = {}) {
  const codex = fakeCodex(answers, { holdExit });
  const clock = fakeClock(Date.parse('2026-12-20T16:00:00.000Z'));
  const events = [];
  const fatal = [];
  const bridge = createCodexBridge({
    sessionId: SESSION_ID, emit: (e) => events.push(e), spawnAppServer: codex.spawn, env, clock,
    onFatal: (why) => fatal.push(why), crowVersion: '1.2.3',
    options: { cwd: '/work/acme', binary: '/opt/codex/bin/codex', resume: null, permissionMode: 'default', model: null, effort: null, gateway: null, ...options },
  });
  const turnOf = (n) => events.filter((e) => e.type.startsWith('turn.') && e.payload.turn_id === codexIds.turn(`T${n}`));
  return { bridge, codex, clock, events, fatal, turnOf };
}

const message = (bridge, n, text = `message ${n}`) => bridge.handle({ op: 'message', command_id: uuid(n), text });
const runTurn = (codex, n) => {
  codex.last.notify('turn/started', { turn: { id: `T${n}`, status: 'inProgress' } });
  codex.last.notify('turn/completed', { turn: { id: `T${n}`, status: 'completed' } });
};

test('a start loads the thread read-only, and each turn carries the mode\'s policy, the model, the effort and the brief', async () => {
  const { bridge, codex, events } = makeBridge({ answers: {
    'config/read': () => ({ config: {
      sandbox_workspace_write: { writable_roots: ['/home/u/.cache/acme'], network_access: true },
      shell_environment_policy: { inherit: 'all', exclude: ['AWS_*'] },
    } }),
  } });
  await bridge.load();
  const c = codex.last;
  assert.equal(c.opts.codexPath, '/opt/codex/bin/codex');
  assert.equal(c.opts.cwd, '/work/acme');
  assert.deepEqual(c.methods(), ['initialize', 'config/read', 'thread/start']);
  assert.deepEqual(c.params('config/read')[0], { cwd: '/work/acme', includeLayers: false });
  assert.deepEqual(c.params('thread/start')[0], {
    cwd: '/work/acme', approvalPolicy: 'on-request', approvalsReviewer: 'user', sandbox: 'read-only',
    config: { 'shell_environment_policy.exclude': ['AWS_*', GATEWAY_KEY_ENV] },
  });
  // A new thread is nothing to resume until it runs a turn: crowd hears of it then.
  assert.equal(events.some((e) => e.type === 'session.started'), false);
  assert.equal(bridge.conversationId, null);

  assert.equal(message(bridge, 1), null);
  await flush();
  const [first] = c.params('turn/start');
  assert.equal(first.threadId, THREAD);
  assert.equal(first.clientUserMessageId, uuid(1));
  assert.deepEqual(first.input, [{ type: 'text', text: 'message 1', text_elements: [] }]);
  assert.equal(first.approvalPolicy, 'on-request');
  assert.equal(first.approvalsReviewer, 'user');
  assert.deepEqual(first.sandboxPolicy, { type: 'workspaceWrite', writableRoots: ['/home/u/.cache/acme'], networkAccess: true, excludeSlashTmp: false, excludeTmpdirEnvVar: false });
  assert.equal(first.model, 'gpt-test', 'an explicit model, the one the thread loaded with');
  assert.equal(first.effort, 'medium');
  const brief = Object.values(first.additionalContext);
  assert.ok(brief.length >= 1);
  for (const entry of brief) {
    assert.equal(entry.kind, 'application');
    assert.ok(Buffer.byteLength(entry.value, 'utf8') <= BRIEF_ENTRY_MAX_BYTES);
  }
  const briefText = brief.map((e) => e.value).join('');
  assert.ok(briefText.startsWith(CODEX_QUESTION_BRIEF));
  assert.match(briefText, /Permission mode/);
  runTurn(codex, 1);
  const started = events.find((e) => e.type === 'session.started');
  assert.equal(started.payload.harness, 'codex');
  assert.equal(started.payload.conversation_id, THREAD);
  assert.equal(started.payload.harness_version, '0.171.0');
  assert.equal(started.payload.model, 'gpt-test');
  assert.equal(events[0], started, 'before the turn it came with');
  assert.equal(bridge.conversationId, THREAD);

  // The same brief isn't sent again.
  message(bridge, 2);
  await flush();
  assert.equal('additionalContext' in c.params('turn/start')[1], false);
  runTurn(codex, 2);

  // A new mode is a new policy, and a new brief.
  bridge.setOptions({ permission_mode: 'plan', model: 'gpt-other', effort: 'high' });
  message(bridge, 3);
  await flush();
  const third = c.params('turn/start')[2];
  assert.equal(third.approvalPolicy, 'untrusted');
  assert.deepEqual(third.sandboxPolicy, { type: 'readOnly' });
  assert.equal(third.model, 'gpt-other');
  assert.equal(third.effort, 'high');
  assert.ok(third.additionalContext);
  assert.notEqual(Object.values(third.additionalContext).map((e) => e.value).join(''), briefText);
  runTurn(codex, 3);
  assertValid(events);
  await bridge.close();
  assert.equal(c.closed, true);
});

test('Crow\'s session skills are an extra skills root set before the thread loads, on every app-server (crow#1989)', async () => {
  const { bridge, codex } = makeBridge({ options: { skillsPlugin: '/dev/.claude/session-plugin' } });
  await bridge.load();
  assert.deepEqual(codex.last.params('skills/extraRoots/set'), [{ extraRoots: ['/dev/.claude/session-plugin/skills'] }]);
  const sent = codex.last.methods();
  assert.ok(sent.indexOf('skills/extraRoots/set') < sent.indexOf('thread/start'), sent.join());

  const resumed = makeBridge({ options: { resume: THREAD, skillsPlugin: '/dev/.claude/session-plugin' } });
  await resumed.bridge.load();
  const order = resumed.codex.last.methods();
  assert.ok(order.indexOf('skills/extraRoots/set') < order.indexOf('thread/resume'), order.join());
});

test('a Codex that refuses the skills root still starts the session; one that dies there doesn\'t (crow#1989)', async () => {
  const failing = (kind) => makeBridge({ options: { skillsPlugin: '/dev/.claude/session-plugin' }, answers: {
    'skills/extraRoots/set': () => { throw Object.assign(new Error('unknown method'), { kind }); },
  } });
  const refused = failing('rpc');
  await refused.bridge.load();
  assert.equal(refused.codex.last.params('thread/start').length, 1);
  const dead = failing('exited');
  await assert.rejects(dead.bridge.load(), /unknown method/);
  assert.equal(dead.codex.last.params('thread/start').length, 0);
});

test('an extra Manager\'s development root is a writable root of every workspace-write turn (crow#1875)', async () => {
  const { bridge, codex } = makeBridge({
    options: { cwd: '/dev/.crow/managers/m', permissionMode: 'auto', writableRoots: ['/dev'] },
    answers: { 'config/read': () => ({ config: { sandbox_workspace_write: { writable_roots: ['/home/u/.cache'] } } }) },
  });
  await bridge.load();
  const c = codex.last;
  assert.equal(c.params('thread/start')[0].sandbox, 'read-only', 'a load stays read-only');
  message(bridge, 1);
  await flush();
  assert.deepEqual(c.params('turn/start')[0].sandboxPolicy.writableRoots, ['/home/u/.cache', '/dev']);
  assert.equal(c.params('turn/start')[0].approvalsReviewer, 'auto_review');
  runTurn(codex, 1);
  bridge.setOptions({ permission_mode: 'plan' });
  message(bridge, 2);
  await flush();
  assert.deepEqual(c.params('turn/start')[1].sandboxPolicy, { type: 'readOnly' });
  runTurn(codex, 2);
  await bridge.close();
});

test('a review loads none of the clone\'s config, on every load, and refuses one that would load a trusted .codex/ (crow#1875)', async () => {
  const layers = { current: [] };
  const answers = {
    'config/read': () => ({ config: { shell_environment_policy: { exclude: ['AWS_*'] } }, origins: {}, layers: layers.current }),
  };
  const { bridge, codex } = makeBridge({
    answers, options: { cwd: '/dev/crow-reviews/acme-42', permissionMode: 'auto', reviewIsolation: true },
  });
  assert.equal(bridge.reviewIsolation, true);
  await bridge.load();
  const c = codex.last;
  assert.deepEqual(c.params('config/read')[0], { cwd: '/dev/crow-reviews/acme-42', includeLayers: true });
  const start = c.params('thread/start')[0];
  assert.deepEqual(start.config.projects, { '/dev/crow-reviews/acme-42': { trust_level: 'untrusted' } });
  assert.equal(start.config.project_doc_max_bytes, 0);
  assert.deepEqual(start.config['shell_environment_policy.exclude'], ['AWS_*', GATEWAY_KEY_ENV]);
  assert.equal(start.approvalsReviewer, 'auto_review', 'the auto-reviewer, as CROW-1406 on the terminal');
  message(bridge, 1);
  await flush();
  assert.equal(c.params('turn/start')[0].approvalsReviewer, 'auto_review');
  runTurn(codex, 1);

  // A force stop, then the PR head's .codex/ back in a clone the operator trusts:
  // the next load refuses, and nothing loads the thread.
  await bridge.forceStop();
  layers.current = [{ name: { type: 'project', dotCodexFolder: '/dev/crow-reviews/acme-42/.codex' }, version: 'x', config: {}, disabledReason: null }];
  await assert.rejects(bridge.load(), /Crow won't run this review: Codex would load the pull request's own config from \/dev\/crow-reviews\/acme-42\/\.codex/);
  const refused = codex.last;
  assert.deepEqual(refused.methods(), ['initialize', 'config/read']);

  // An answer with no layers at all can't show what loads: refused too.
  const saved = layers.current;
  layers.current = undefined;
  await assert.rejects(bridge.load(), /Crow won't run this review: Codex didn't list the config layers it loads/);
  assert.deepEqual(codex.last.methods(), ['initialize', 'config/read']);
  layers.current = saved;

  // An untrusted .codex/ is listed with why it isn't loaded: the resume goes ahead, isolated again.
  layers.current = [{ ...layers.current[0], disabledReason: 'To load project-local config, hooks, and exec policies, add it as a trusted project.' }];
  await bridge.load();
  const resumed = codex.last;
  assert.deepEqual(resumed.methods(), ['initialize', 'config/read', 'thread/resume']);
  assert.deepEqual(resumed.params('thread/resume')[0].config.projects, { '/dev/crow-reviews/acme-42': { trust_level: 'untrusted' } });
  assert.equal(resumed.params('thread/resume')[0].config.project_doc_max_bytes, 0);
  await bridge.close();

  // A work session's load asks for no layers and sends no isolation.
  const work = makeBridge({ answers });
  assert.equal(work.bridge.reviewIsolation, false);
  await work.bridge.load();
  assert.deepEqual(work.codex.last.params('config/read')[0], { cwd: '/work/acme', includeLayers: false });
  assert.equal('projects' in work.codex.last.params('thread/start')[0].config, false);
  await work.bridge.close();
});

test('a review keeps its clone untrusted under the clone\'s real path too', async () => {
  // The bridge's own realpath sees through a symlinked development root.
  const codex = fakeCodex();
  const linked = createCodexBridge({
    sessionId: SESSION_ID, emit: () => {}, spawnAppServer: codex.spawn, env: {}, clock: fakeClock(0),
    realpath: (p) => p.replace('/dev/', '/Volumes/work/dev/'),
    options: { cwd: '/dev/crow-reviews/acme-42', binary: '/opt/codex/bin/codex', permissionMode: 'default', reviewIsolation: true },
  });
  await linked.load();
  assert.deepEqual(Object.keys(codex.last.params('thread/start')[0].config.projects),
    ['/dev/crow-reviews/acme-42', '/Volumes/work/dev/crow-reviews/acme-42']);
  await linked.close();
});

test('a gateway session routes through crow-corveil: the upstream from the account, the key only in the environment', async () => {
  const env = { PATH: '/bin', [GATEWAY_KEY_ENV]: 'sk-citadel-TESTTESTTEST', CROW_SESSION_ID: 'another-session' };
  const { bridge, codex } = makeBridge({
    env, options: { gateway: { base_url: 'https://gw.example.test/v1', upstream: 'auto' } },
    answers: { 'account/read': () => ({ account: { type: 'apiKey' }, requiresOpenaiAuth: true }) },
  });
  await bridge.load();
  const c = codex.last;
  assert.deepEqual(c.methods(), ['initialize', 'config/read', 'account/read', 'thread/start']);
  assert.deepEqual(c.params('account/read')[0], { refreshToken: false });
  const { config } = c.params('thread/start')[0];
  assert.equal(config.model_provider, 'crow-corveil');
  assert.equal(config['model_providers.crow-corveil'].http_headers['X-Corveil-Upstream'], 'openai_api');
  assert.equal(c.opts.env[GATEWAY_KEY_ENV], 'sk-citadel-TESTTESTTEST', 'Codex reads the key from its environment');
  assert.equal(c.opts.env[GATEWAY_SESSION_ENV], SESSION_ID);
  assert.equal(c.opts.env[GATEWAY_VERSION_ENV], '1.2.3');
  assert.equal(JSON.stringify(c.sent).includes('sk-citadel'), false, 'the key is never in what Crow sends Codex');
  await bridge.close();

  // A fixed upstream needs no account.
  const fixed = makeBridge({ env, options: { gateway: { base_url: 'https://gw.example.test/v1', upstream: 'chatgpt_codex' } } });
  await fixed.bridge.load();
  assert.deepEqual(fixed.codex.last.methods(), ['initialize', 'config/read', 'thread/start']);
  assert.equal(fixed.codex.last.params('thread/start')[0].config['model_providers.crow-corveil'].http_headers['X-Corveil-Upstream'], 'chatgpt_codex');
  await fixed.bridge.close();
});

test('a resume loads the stored thread without its turns, and fails loudly rather than start a new one', async () => {
  const { bridge, codex } = makeBridge({ options: { resume: THREAD, model: 'gpt-pinned' } });
  await bridge.load();
  assert.deepEqual(codex.last.params('thread/resume')[0], {
    threadId: THREAD, cwd: '/work/acme', approvalPolicy: 'on-request', approvalsReviewer: 'user', sandbox: 'read-only',
    config: { 'shell_environment_policy.exclude': [GATEWAY_KEY_ENV] }, model: 'gpt-pinned', excludeTurns: true,
  });
  await bridge.close();

  const lost = makeBridge({ options: { resume: THREAD }, answers: { 'thread/resume': () => { throw new Error('no rollout found for thread id'); } } });
  await assert.rejects(lost.bridge.load(), new RegExp(`Codex couldn't resume conversation ${THREAD}: no rollout found`));
  assert.equal(lost.codex.last.params('thread/start').length, 0, 'never a new thread in its place');
  assert.ok(lost.codex.last.retired);
  assert.equal(lost.events.length, 0);
});

// What Codex refuses a resume with (crow#1874), handled as T3 Code handles it
// (CodexAdapter.ts at 92faad2271), in Codex 0.171.0's words.
const ARCHIVED = `session ${THREAD} is archived. Run \`codex unarchive ${THREAD}\` to unarchive it first.`;
const CLOSING = `thread ${THREAD} is closing; retry thread/resume after the thread is closed`;
const WRITER = `thread ${THREAD} already has an active writer`;
const PROVIDER = "failed to load configuration: Cannot change this thread's model provider from `openai` to `crow-corveil` on resume.";
const refuseOnce = (message) => {
  let refused = false;
  return (p) => {
    if (!refused) { refused = true; throw Object.assign(new Error(message), { code: -32600 }); }
    return { thread: { id: p.threadId }, model: 'gpt-test', reasoningEffort: 'medium', cwd: p.cwd, modelProvider: 'openai' };
  };
};

test('an archived thread is unarchived, then resumed', async () => {
  const { bridge, codex } = makeBridge({ options: { resume: THREAD }, answers: { 'thread/resume': refuseOnce(ARCHIVED), 'thread/unarchive': () => ({ thread: { id: THREAD } }) } });
  await bridge.load();
  assert.deepEqual(codex.last.methods(), ['initialize', 'config/read', 'thread/resume', 'thread/unarchive', 'thread/resume']);
  assert.deepEqual(codex.last.params('thread/unarchive')[0], { threadId: THREAD });
  assert.equal(bridge.conversationId, THREAD);
  await bridge.close();

  // Once: a thread still archived after it fails the load with what to do.
  const stuck = makeBridge({ options: { resume: THREAD }, answers: {
    'thread/resume': () => { throw new Error(ARCHIVED); }, 'thread/unarchive': () => ({ thread: { id: THREAD } }),
  } });
  await assert.rejects(stuck.bridge.load(), /is archived/);
  assert.equal(stuck.codex.last.params('thread/unarchive').length, 1);
  assert.equal(stuck.codex.last.params('thread/start').length, 0, 'never a new thread in its place');

  const refused = makeBridge({ options: { resume: THREAD }, answers: {
    'thread/resume': refuseOnce(ARCHIVED), 'thread/unarchive': () => { throw new Error('permission denied'); },
  } });
  await assert.rejects(refused.bridge.load(), new RegExp(`it is archived, and Codex didn't unarchive it: permission denied\\. Run codex unarchive ${THREAD}, then try again\\.$`));
});

test('a thread Codex is still closing is resumed once it has closed, or after CLOSING_WAIT_MS', async () => {
  const { bridge, codex } = makeBridge({ options: { resume: THREAD }, answers: { 'thread/resume': refuseOnce(CLOSING) } });
  const loading = bridge.load();
  await flush();
  assert.equal(codex.last.params('thread/resume').length, 1, 'it waits');
  codex.last.notify('thread/closed', {});
  await loading;
  assert.equal(codex.last.params('thread/resume').length, 2);
  await bridge.close();

  const quiet = makeBridge({ options: { resume: THREAD }, answers: { 'thread/resume': refuseOnce(CLOSING) } });
  const later = quiet.bridge.load();
  await flush();
  quiet.clock.advance(CLOSING_WAIT_MS - 1);
  await flush();
  assert.equal(quiet.codex.last.params('thread/resume').length, 1);
  quiet.clock.advance(1);
  await later;
  assert.equal(quiet.codex.last.params('thread/resume').length, 2);
  await quiet.bridge.close();

  const still = makeBridge({ options: { resume: THREAD }, answers: { 'thread/resume': () => { throw new Error(CLOSING); } } });
  const failing = still.bridge.load();
  await flush();
  still.codex.last.notify('thread/closed', {});
  await assert.rejects(failing, /Codex was still closing it\. Try again in a moment\./);
});

test('another writer and a changed provider fail the load with what to do', async () => {
  const writer = makeBridge({ options: { resume: THREAD }, answers: { 'thread/resume': () => { throw Object.assign(new Error(WRITER), { code: -32600 }); } } });
  await assert.rejects(writer.bridge.load(), (e) => {
    assert.match(e.message, new RegExp(`^Codex couldn't resume conversation ${THREAD}: thread ${THREAD} already has an active writer\\. Another Codex process`));
    assert.match(e.message, /a codex in a terminal, the Codex app or an IDE/);
    assert.match(e.message, /Quit it, then try again\.$/);
    return true;
  });
  assert.equal(writer.codex.last.params('thread/resume').length, 1, 'never resumed again: the other writer holds it');
  assert.equal(writer.codex.last.params('thread/start').length, 0);

  const provider = makeBridge({ options: { resume: THREAD }, answers: { 'thread/resume': () => { throw new Error(PROVIDER); } } });
  await assert.rejects(provider.bridge.load(), (e) => {
    assert.match(e.message, /only under the model provider it was recorded under/);
    // A Manager's gateway may be the Manager gateway, not a workspace's (crow#1874).
    assert.match(e.message, /Route that gateway for Codex as it was \(a Manager's is its workspace's if it is tagged with one, else the Manager gateway\), or start a new session\.$/);
    return true;
  });
  assert.equal(resumeRefusal(THREAD, 'no rollout found for thread id'), `Codex couldn't resume conversation ${THREAD}: no rollout found for thread id.`);
});

test('importHistory reads the resumed thread\'s turns from its own app-server', async () => {
  const turns = [
    { id: 'H1', status: 'completed', startedAt: 1798000000, completedAt: 1798000002, durationMs: 2000, itemsView: 'full', items: [
      { type: 'userMessage', id: 'u1', clientId: uuid(1), content: [{ type: 'text', text: 'run the tests' }], startedAtMs: 1798000000000 },
      { type: 'agentMessage', id: 'm1', text: 'All pass.', startedAtMs: 1798000001000, completedAtMs: 1798000001500 },
    ] },
  ];
  const { bridge, codex, events } = makeBridge({ options: { resume: THREAD }, answers: {
    'thread/turns/list': (p) => ({ data: p.cursor ? [] : [...turns].reverse(), nextCursor: null }),
  } });
  await bridge.load();
  const history = await bridge.importHistory();
  assert.deepEqual(codex.last.params('thread/turns/list')[0], { threadId: THREAD, cursor: null, limit: 25, sortDirection: 'desc', itemsView: 'full' });
  assertValid(history.events);
  assert.deepEqual([history.turnsShown, history.turnsTotal, history.partial], [1, 1, false]);
  assert.equal(history.events.find((e) => e.type === 'turn.started').payload.turn_id, codexIds.turn('H1'));
  assert.equal(history.events.find((e) => e.payload.kind === 'user_message').payload.item_id, codexIds.item(THREAD, uuid(1)));
  assert.equal(events.filter((e) => e.payload && e.payload.imported).length, 0, 'it returns them; the runner sends them');
  await bridge.close();

  // A new thread has no earlier turns to read.
  const fresh = makeBridge();
  await fresh.bridge.load();
  await assert.rejects(fresh.bridge.importHistory(), /no resumed conversation is loaded/);
  await fresh.bridge.close();
});

/**
 * Answers that keep Codex's rule for a thread on disk: a new thread has no
 * rollout until its first turn, and `thread/resume` refuses one without
 * (thread_processor.rs at rust-v0.171.0). `ids` name the threads
 * `thread/start` makes, in order; `refuse` fails that many `turn/start`s first.
 */
function codexThreadStore(ids, { refuse = 0 } = {}) {
  const rollouts = new Set();
  let started = 0;
  let turns = 0;
  const loaded = (id, p) => ({ thread: { id }, model: 'gpt-test', reasoningEffort: 'medium', cwd: p.cwd, modelProvider: 'openai' });
  return {
    rollouts,
    'thread/start': (p) => { started += 1; return loaded(ids[started - 1], p); },
    'thread/resume': (p) => {
      if (!rollouts.has(p.threadId)) throw new Error(`no rollout found for thread id ${p.threadId}`);
      return loaded(p.threadId, p);
    },
    'turn/start': (p) => {
      if (refuse > 0) { refuse -= 1; throw new Error('the turn was refused'); }
      rollouts.add(p.threadId);
      turns += 1;
      return { turn: { id: `T${turns}`, status: 'inProgress', items: [] } };
    },
  };
}

const NEW_THREADS = ['019f3b2a-0000-7000-8000-00000000a001', '019f3b2a-0000-7000-8000-00000000a002'];

test('a new thread is no conversation until it ran a turn: crowd hears of it then, and one that never ran is started anew, not resumed', async () => {
  const [FIRST, SECOND] = NEW_THREADS;
  const threadCalls = (codex) => codex.clients.map((c) => c.methods().filter((m) => m.startsWith('thread/')));
  const turnOn = (c, thread, id) => {
    c.notify('turn/started', { threadId: thread, turn: { id, status: 'inProgress' } });
    c.notify('turn/completed', { threadId: thread, turn: { id, status: 'completed' } });
  };
  // A force stop before the first message: that thread is nothing to resume.
  {
    const store = codexThreadStore(NEW_THREADS);
    const { bridge, codex, events } = makeBridge({ answers: store });
    await bridge.load();
    assert.equal(bridge.conversationId, null);
    bridge.forceStop();
    message(bridge, 1);
    await flush();
    assert.deepEqual(threadCalls(codex), [['thread/start'], ['thread/start']], 'a new thread, never a resume of the first');
    assert.equal(codex.last.params('turn/start')[0].threadId, SECOND);
    turnOn(codex.last, SECOND, 'T1');
    await flush();
    assert.deepEqual(events.filter((e) => e.type === 'session.started').map((e) => e.payload.conversation_id), [SECOND],
      'crowd is told only of the thread that ran a turn');
    assert.equal(events.find((e) => e.type === 'turn.completed').payload.status, 'completed');
    assert.equal(bridge.conversationId, SECOND);
    // Once it ran a turn, it is the conversation: a reload resumes it.
    bridge.forceStop();
    message(bridge, 2);
    await flush();
    assert.deepEqual(codex.last.params('thread/resume').map((p) => p.threadId), [SECOND]);
    assert.equal(codex.last.params('turn/start')[0].threadId, SECOND);
    assertValid(events);
  }
  // A first turn Codex refuses shows as failed, though no session.started
  // comes for it; the next one that runs announces the thread.
  {
    const store = codexThreadStore([FIRST], { refuse: 1 });
    const { bridge, codex, events } = makeBridge({ answers: store });
    await bridge.load();
    message(bridge, 1);
    await flush();
    assert.equal(events.some((e) => e.type === 'session.started'), false);
    const failed = events.find((e) => e.type === 'turn.completed');
    assert.equal(failed.payload.status, 'failed');
    assert.match(failed.payload.failure.message, /the turn was refused/);
    assert.equal(bridge.conversationId, null);
    message(bridge, 2);
    await flush();
    turnOn(codex.last, FIRST, 'T1');
    await flush();
    const started = events.findIndex((e) => e.type === 'session.started');
    assert.equal(events[started].payload.conversation_id, FIRST);
    assert.ok(started < events.findIndex((e) => e.type === 'turn.started' && e.payload.turn_id === codexIds.turn('T1')), 'before the turn it came with');
    assertValid(events);
  }
});

test('a load that hangs gives up inside crowd\'s command wait', async () => {
  const { bridge, codex, clock } = makeBridge({ answers: { initialize: () => new Promise(() => {}) } });
  const loading = bridge.load();
  await flush();
  clock.advance(LOAD_TIMEOUT_MS);
  await assert.rejects(loading, /didn't load the conversation in 25 s/);
  assert.ok(codex.last.retired);
  assert.ok(LOAD_TIMEOUT_MS < 30_000);
});

test('a turn/start Codex refuses fails the message\'s own turn', async () => {
  const { bridge, events } = makeBridge({ answers: { 'turn/start': () => { throw new Error('model gpt-nope does not exist'); } } });
  await bridge.load();
  message(bridge, 1);
  await flush();
  const done = events.find((e) => e.type === 'turn.completed');
  assert.equal(done.payload.status, 'failed');
  assert.equal(done.payload.failure.code, 'turn_start_failed');
  assert.match(done.payload.failure.message, /gpt-nope/);
  const user = events.filter((e) => e.payload.item_id === codexIds.item(THREAD, uuid(1)));
  assert.equal(user[0].payload.kind, 'user_message');
  assert.equal(bridge.translator.openTurnId, null);
  assertValid(events);
});

test('messages sent while a turn runs wait, shown queued, and run in order', async () => {
  const { bridge, codex, events } = makeBridge();
  await bridge.load();
  message(bridge, 1);
  await flush();
  codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  message(bridge, 2);
  await flush();
  assert.equal(codex.last.params('turn/start').length, 1);
  const queued = events.find((e) => e.payload.item_id === codexIds.item(THREAD, uuid(2)));
  assert.equal(queued.payload.status, 'pending');
  assert.equal(queued.payload.delivery, 'queue');
  assert.equal(bridge.waitingMessages, 1);
  codex.last.notify('turn/completed', { turn: { id: 'T1', status: 'completed' } });
  await flush();
  assert.equal(codex.last.params('turn/start').length, 2);
  assert.equal(codex.last.params('turn/start')[1].clientUserMessageId, uuid(2));
  runTurn(codex, 2);
  assertValid(events);
});

test('an app-server that dies mid-turn fails the turn naming its stderr, and the session ends', async () => {
  const { bridge, codex, events, fatal } = makeBridge();
  await bridge.load();
  message(bridge, 1);
  await flush();
  codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  codex.last.notify('item/started', { turnId: 'T1', item: { type: 'commandExecution', id: 'call_1', command: 'make', cwd: '/work/acme', status: 'inProgress', commandActions: [] } });
  message(bridge, 2);
  await flush();
  const why = "Codex app-server exited with code 101: thread 'main' panicked at core/src/codex.rs:88";
  codex.last.die(why);
  const done = events.find((e) => e.type === 'turn.completed');
  assert.equal(done.payload.status, 'failed');
  assert.equal(done.payload.failure.class, 'transport_error');
  assert.match(done.payload.failure.message, /panicked at core\/src\/codex\.rs/);
  const command = events.filter((e) => e.payload.item_id === codexIds.item(THREAD, 'call_1')).at(-1);
  assert.equal(command.payload.status, 'interrupted');
  const waiting = events.filter((e) => e.payload.item_id === codexIds.item(THREAD, uuid(2))).at(-1);
  assert.equal(waiting.payload.status, 'cancelled');
  const exited = events.find((e) => e.type === 'notice' && e.payload.code === 'codex_exited');
  assert.equal(exited.payload.level, 'error');
  assert.match(exited.payload.text, /panicked/);
  assert.deepEqual(fatal, [why]);
  assert.equal(message(bridge, 3), 'Codex stopped unexpectedly');
  assertValid(events);
});

test('a force stop interrupts the turn, and the next message resumes the thread on a new app-server', async () => {
  const { bridge, codex, events, fatal } = makeBridge();
  await bridge.load();
  message(bridge, 1);
  await flush();
  codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  assert.equal(bridge.forceStop(), true);
  assert.equal(codex.clients[0].retired, 'force stopped');
  assert.equal(events.find((e) => e.type === 'turn.completed').payload.status, 'interrupted');
  assert.deepEqual(fatal, [], 'a force stop is no crash');
  assert.equal(bridge.running, false);

  message(bridge, 2);
  await flush();
  assert.equal(codex.clients.length, 2);
  const again = codex.clients[1];
  assert.deepEqual(again.methods(), ['initialize', 'config/read', 'thread/resume', 'turn/start']);
  assert.equal(again.params('thread/resume')[0].threadId, THREAD);
  assert.equal(again.params('thread/resume')[0].excludeTurns, true);
  assert.equal(events.filter((e) => e.type === 'session.started').length, 1, 'the same thread says nothing new');
  runTurn(codex, 2);
  assertValid(events);
});

test('a force stop with a message waiting runs it on a new app-server, never the stopped one', async () => {
  const { bridge, codex, events } = makeBridge();
  await bridge.load();
  message(bridge, 1);
  await flush();
  codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  message(bridge, 2);
  await flush();
  assert.equal(bridge.waitingMessages, 1);
  assert.equal(bridge.forceStop(), true);
  await flush();
  const [stopped, fresh] = codex.clients;
  assert.deepEqual(stopped.params('turn/start').map((p) => p.clientUserMessageId), [uuid(1)], 'nothing more went to the stopped app-server');
  assert.ok(fresh, 'the waiting message started a new app-server');
  assert.deepEqual(fresh.methods(), ['initialize', 'config/read', 'thread/resume', 'turn/start']);
  assert.equal(fresh.params('turn/start')[0].clientUserMessageId, uuid(2));
  runTurn(codex, 2);
  const userItem = events.filter((e) => e.payload.item_id === codexIds.item(THREAD, uuid(2))).at(-1);
  assert.equal(userItem.payload.status, 'completed');
  assert.equal(events.filter((e) => e.type === 'turn.completed').map((e) => e.payload.status).join(), 'interrupted,completed');
  assert.equal(bridge.waitingMessages, 0);
  assertValid(events);
});

test('after a force stop the next load waits for the stopped app-server to exit, for a bounded time', async () => {
  const { bridge, codex, clock, events } = makeBridge({ holdExit: true });
  await bridge.load();
  message(bridge, 1);
  await flush();
  codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  bridge.forceStop();
  message(bridge, 2);
  await flush();
  // It holds the thread until it exits: a second app-server would be refused it.
  assert.equal(codex.clients.length, 1, 'no second app-server while the first is alive');
  assert.equal(bridge.waitingMessages, 1);
  codex.clients[0].exit();
  await flush();
  assert.equal(codex.clients.length, 2);
  assert.equal(codex.clients[1].params('turn/start')[0].clientUserMessageId, uuid(2));
  runTurn(codex, 2);
  // One that never says it exited doesn't hold the session for good.
  bridge.forceStop();
  message(bridge, 3);
  await flush();
  assert.equal(codex.clients.length, 2);
  clock.advance(RETIRED_EXIT_WAIT_MS - 1);
  await flush();
  assert.equal(codex.clients.length, 2);
  clock.advance(1);
  await flush();
  assert.equal(codex.clients.length, 3);
  assert.equal(codex.clients[2].params('turn/start')[0].clientUserMessageId, uuid(3));
  assertValid(events);
});

test('a turn/start the app-server refuses fails its message, whichever app-server it went to', async () => {
  const { bridge, codex, events } = makeBridge({ answers: { 'turn/start': () => { throw new Error('busy'); } } });
  await bridge.load();
  message(bridge, 1);
  await flush();
  const failed = events.find((e) => e.type === 'turn.completed');
  assert.equal(failed.payload.status, 'failed');
  assert.match(failed.payload.failure.message, /busy/);
  assert.equal(bridge.waitingMessages, 0);
  assert.equal(codex.clients.length, 1);
});

test('going back to the default model or effort names the default on the next turn: Codex keeps the last one otherwise', async () => {
  const sentOn = (c) => c.params('turn/start').map((p) => `${p.model}/${p.effort}`);
  // The user's config names the default.
  {
    const { bridge, codex } = makeBridge({ answers: { 'config/read': () => ({ config: { model: 'gpt-conf', model_reasoning_effort: 'low' } }) } });
    await bridge.load();
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ model: 'gpt-x', effort: 'high' });
    message(bridge, 2); await flush(); runTurn(codex, 2);
    bridge.setOptions({ model: null, effort: null });
    assert.equal(bridge.model, null, 'the default, named on the next turn');
    message(bridge, 3); await flush(); runTurn(codex, 3);
    assert.deepEqual(sentOn(codex.last), ['gpt-test/medium', 'gpt-x/high', 'gpt-conf/low']);
    assert.equal(bridge.model, 'gpt-conf');
    assert.equal(codex.last.params('model/list').length, 0);
  }
  // A new thread Crow named no model for: what Codex loaded it with.
  {
    const { bridge, codex } = makeBridge();
    await bridge.load();
    bridge.setOptions({ model: 'gpt-x', effort: 'high' });
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ model: null, effort: null });
    message(bridge, 2); await flush(); runTurn(codex, 2);
    assert.deepEqual(sentOn(codex.last), ['gpt-x/high', 'gpt-test/medium']);
  }
  // A resumed thread with no default in the config: the catalog's, which a reload doesn't undo.
  {
    const catalog = { data: [
      { id: 'gpt-a', model: 'gpt-a', isDefault: false, defaultReasoningEffort: 'low' },
      { id: 'gpt-b', model: 'gpt-b', isDefault: true, defaultReasoningEffort: 'high' },
    ], nextCursor: null };
    const { bridge, codex } = makeBridge({ options: { resume: THREAD, model: 'gpt-a', effort: 'xhigh' }, answers: { 'model/list': () => catalog } });
    await bridge.load();
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ effort: null });
    message(bridge, 2); await flush(); runTurn(codex, 2);
    bridge.setOptions({ model: null });
    bridge.forceStop();
    message(bridge, 3); await flush(); runTurn(codex, 3);
    // The default model takes its own default effort: gpt-a's was looked up, not chosen.
    assert.deepEqual(codex.clients.flatMap(sentOn), ['gpt-a/xhigh', 'gpt-a/low', 'gpt-b/high']);
  }
  // Codex can't say: that turn stays on the last model, and a notice says so.
  // The next one asks again.
  {
    let offline = true;
    const catalog = { data: [{ id: 'gpt-b', model: 'gpt-b', isDefault: true, defaultReasoningEffort: 'high' }], nextCursor: null };
    const { bridge, codex, events } = makeBridge({ options: { resume: THREAD, model: 'gpt-a', effort: 'low' }, answers: { 'model/list': () => { if (offline) throw new Error('offline'); return catalog; } } });
    await bridge.load();
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ model: null });
    message(bridge, 2); await flush(); runTurn(codex, 2);
    assert.ok(events.some((e) => e.type === 'notice' && e.payload.code === 'options_failed' && /this turn stays on gpt-a/.test(e.payload.text)));
    assert.equal(bridge.model, null, 'still the default, not yet known');
    offline = false;
    message(bridge, 3); await flush(); runTurn(codex, 3);
    assert.deepEqual(sentOn(codex.last), ['gpt-a/low', 'gpt-a/low', 'gpt-b/low'], 'the effort the operator chose stays');
    assertValid(events);
  }
  // A force stop while the default is looked up: the lookup fails with its
  // app-server, and the next turn, on a new one, still goes to the default.
  {
    let lists = 0;
    let fail;
    const catalog = { data: [{ id: 'gpt-b', model: 'gpt-b', isDefault: true, defaultReasoningEffort: 'high' }], nextCursor: null };
    const { bridge, codex, events } = makeBridge({
      options: { resume: THREAD, model: 'gpt-a', effort: 'low' },
      answers: { 'model/list': () => { lists += 1; return lists === 1 ? new Promise((_, reject) => { fail = reject; }) : catalog; } },
    });
    await bridge.load();
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ model: null });
    message(bridge, 2); await flush();
    assert.equal(lists, 1);
    bridge.forceStop();
    fail(new Error('Codex app-server retired: force stop'));
    await flush();
    assert.equal(events.some((e) => e.type === 'notice' && e.payload.code === 'options_failed'), false, 'no turn stayed on anything');
    message(bridge, 3); await flush(); runTurn(codex, 3);
    assert.deepEqual(codex.clients.flatMap(sentOn), ['gpt-a/low', 'gpt-b/low']);
    assertValid(events);
  }
});

test('a new model takes its own default effort unless one was chosen: the config\'s, or the operator\'s', async () => {
  const sentOn = (c) => c.params('turn/start').map((p) => `${p.model}/${p.effort}`);
  const catalog = { data: [
    { id: 'gpt-a', model: 'gpt-a', isDefault: true, defaultReasoningEffort: 'medium' },
    { id: 'gpt-b', model: 'gpt-b', isDefault: false, defaultReasoningEffort: 'low' },
  ], nextCursor: null };
  const loadedAs = (p) => ({ thread: { id: p.threadId || THREAD }, model: 'gpt-a', reasoningEffort: 'xhigh', cwd: p.cwd, modelProvider: 'openai' });
  const answers = (config = {}) => ({
    'config/read': () => ({ config }), 'model/list': () => catalog, 'thread/start': loadedAs, 'thread/resume': loadedAs,
  });
  // Nobody chose an effort: the thread's xhigh was gpt-a's, and gpt-b runs at its own.
  {
    const { bridge, codex } = makeBridge({ answers: answers() });
    await bridge.load();
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ model: 'gpt-b' });
    message(bridge, 2); await flush(); runTurn(codex, 2);
    // Back on gpt-a: what Codex loaded the new thread with, Crow naming nothing, is gpt-a's default.
    bridge.setOptions({ model: 'gpt-a' });
    message(bridge, 3); await flush(); runTurn(codex, 3);
    // A reload between the change and the turn doesn't put the thread's effort back (the resume says xhigh).
    bridge.setOptions({ model: 'gpt-b' });
    bridge.forceStop();
    message(bridge, 4); await flush(); runTurn(codex, 4);
    assert.deepEqual(codex.clients.flatMap(sentOn), ['gpt-a/xhigh', 'gpt-b/low', 'gpt-a/xhigh', 'gpt-b/low']);
  }
  // The effort set back to the default, then the model changed: the new model's default.
  {
    const { bridge, codex } = makeBridge({ answers: answers() });
    await bridge.load();
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ effort: null });
    message(bridge, 2); await flush(); runTurn(codex, 2);
    bridge.setOptions({ model: 'gpt-b' });
    message(bridge, 3); await flush(); runTurn(codex, 3);
    assert.deepEqual(sentOn(codex.last), ['gpt-a/xhigh', 'gpt-a/xhigh', 'gpt-b/low']);
  }
  // An effort the operator chose stays (crowd resets one the new model lacks).
  {
    const { bridge, codex } = makeBridge({ answers: answers() });
    await bridge.load();
    bridge.setOptions({ effort: 'high' });
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ model: 'gpt-b' });
    message(bridge, 2); await flush(); runTurn(codex, 2);
    assert.deepEqual(sentOn(codex.last), ['gpt-a/high', 'gpt-b/high']);
  }
  {
    const { bridge, codex } = makeBridge({ options: { effort: 'minimal' }, answers: answers() });
    await bridge.load();
    bridge.setOptions({ model: 'gpt-b' });
    message(bridge, 1); await flush(); runTurn(codex, 1);
    assert.deepEqual(sentOn(codex.last), ['gpt-b/minimal'], 'chosen at start');
  }
  // So does the user's config's.
  {
    const { bridge, codex } = makeBridge({ answers: answers({ model_reasoning_effort: 'high' }) });
    await bridge.load();
    message(bridge, 1); await flush(); runTurn(codex, 1);
    bridge.setOptions({ model: 'gpt-b' });
    message(bridge, 2); await flush(); runTurn(codex, 2);
    assert.deepEqual(sentOn(codex.last), ['gpt-a/xhigh', 'gpt-b/high']);
    assert.equal(codex.last.params('model/list').length, 0);
  }
});

test('optionsInEffect names what the next turn runs on: the chosen, the loaded, then the catalog\'s default', async () => {
  const catalog = { data: [
    { id: 'gpt-a', model: 'gpt-a', isDefault: false, defaultReasoningEffort: 'low' },
    { id: 'gpt-b', model: 'gpt-b', isDefault: true, defaultReasoningEffort: 'high' },
  ], nextCursor: null };
  {
    // Nothing chosen: what Codex loaded the thread with.
    const { bridge, codex } = makeBridge();
    await bridge.load();
    assert.deepEqual(await bridge.optionsInEffect(), { model: 'gpt-test', effort: 'medium' });
    assert.equal(codex.last.params('model/list').length, 0);
  }
  {
    // Back to the default on a resumed thread: the catalog's, as the next turn then names it.
    const { bridge, codex } = makeBridge({ options: { resume: THREAD, model: 'gpt-a', effort: 'xhigh' }, answers: { 'model/list': () => catalog } });
    await bridge.load();
    assert.deepEqual(await bridge.optionsInEffect(), { model: 'gpt-a', effort: 'xhigh' });
    bridge.setOptions({ model: null, effort: null });
    assert.deepEqual(await bridge.optionsInEffect(), { model: 'gpt-b', effort: 'high' });
    assert.equal(bridge.model, null, 'a read changes nothing');
    message(bridge, 1);
    await flush();
    const [turn] = codex.last.params('turn/start');
    assert.deepEqual([turn.model, turn.effort], ['gpt-b', 'high']);
    assert.equal(codex.last.params('model/list').length, 1);
  }
  {
    // Codex can't list its models: unknown, never the last turn's.
    const { bridge } = makeBridge({ options: { resume: THREAD, model: 'gpt-a', effort: 'low' }, answers: { 'model/list': () => { throw new Error('offline'); } } });
    await bridge.load();
    bridge.setOptions({ model: null, effort: null });
    assert.deepEqual(await bridge.optionsInEffect(), { model: null, effort: null });
  }
});

/** A `turn/start` answer the test gives when it chooses: `answers['turn/start']` and its `release(n)`. */
function heldTurnStarts(held = [1]) {
  const waiting = new Map();
  let turns = 0;
  return {
    'turn/start': () => {
      turns += 1;
      const answer = { turn: { id: `T${turns}`, status: 'inProgress', items: [] } };
      if (!held.includes(turns)) return answer;
      return new Promise((resolve) => { waiting.set(turns, () => resolve(answer)); });
    },
    release(n) { waiting.get(n)(); },
  };
}

test('the brief Codex is taken to have is the one the turn sent, though the mode changed while Codex answered', async () => {
  const held = heldTurnStarts([1]);
  const { bridge, codex, events } = makeBridge({ answers: held });
  await bridge.load();
  message(bridge, 1);
  await flush();
  const briefOf = (p) => Object.values(p.additionalContext || {}).map((e) => e.value).join('');
  assert.equal(briefOf(codex.last.params('turn/start')[0]), codexBrief({ permissionMode: 'default' }));
  // Plan mode, while Codex hasn't answered turn 1's turn/start.
  bridge.setOptions({ permission_mode: 'plan' });
  held.release(1);
  await flush();
  runTurn(codex, 1);
  message(bridge, 2);
  await flush();
  const second = codex.last.params('turn/start')[1];
  assert.equal(second.approvalPolicy, 'untrusted');
  assert.equal(briefOf(second), codexBrief({ permissionMode: 'plan' }), 'turn 2 tells Codex it is in plan mode');
  runTurn(codex, 2);
  message(bridge, 3);
  await flush();
  assert.equal('additionalContext' in codex.last.params('turn/start')[2], false, 'and only once');
  assertValid(events);
});

test('a model set_options names while Codex lists its models wins over the default being looked up', async () => {
  const catalog = { data: [
    { id: 'gpt-b', model: 'gpt-b', isDefault: true, defaultReasoningEffort: 'high' },
    { id: 'gpt-chosen', model: 'gpt-chosen', isDefault: false, defaultReasoningEffort: 'minimal' },
  ], nextCursor: null };
  let listed;
  const { bridge, codex, events } = makeBridge({
    options: { resume: THREAD, model: 'gpt-a', effort: 'low' },
    answers: { 'model/list': () => new Promise((resolve) => { listed = () => resolve(catalog); }) },
  });
  await bridge.load();
  message(bridge, 1); await flush(); runTurn(codex, 1);
  bridge.setOptions({ model: null });
  message(bridge, 2);
  await flush();
  assert.equal(codex.last.params('model/list').length, 1, 'the default model is looked up');
  assert.equal(codex.last.params('turn/start').length, 1);
  bridge.setOptions({ model: 'gpt-chosen' });
  listed();
  await flush();
  const second = codex.last.params('turn/start')[1];
  assert.equal(second.model, 'gpt-chosen');
  assert.equal(second.effort, 'low', 'the effort the operator kept');
  assert.equal(bridge.model, 'gpt-chosen');
  runTurn(codex, 2);
  // Back to both defaults: the catalog, read once, names them.
  bridge.setOptions({ model: null, effort: null });
  message(bridge, 3);
  await flush();
  assert.equal(codex.last.params('turn/start')[2].model, 'gpt-b');
  assert.equal(codex.last.params('model/list').length, 1);
  assert.equal(codex.last.params('turn/start')[2].effort, 'high');
  assertValid(events);
});

test('what Codex says while the thread loads is shown: after session.started, or as the failed load\'s warnings', async () => {
  const configWarning = { summary: 'Unknown key `modle` in config.toml', details: 'did you mean `model`?', path: '/home/u/.codex/config.toml' };
  const mcpFailed = { name: 'linear', status: 'failed', error: 'spawn linear-mcp ENOENT' };
  const resumed = (p) => ({ thread: { id: p.threadId }, model: 'gpt-test', reasoningEffort: 'medium', cwd: p.cwd });
  let failResume = false;
  const { bridge, codex, events } = makeBridge({
    options: { resume: THREAD },
    answers: {
      initialize: (c) => { c.notify('configWarning', configWarning); return Promise.resolve({ codexVersion: '0.171.0' }); },
      'thread/resume': (p, c) => {
        c.notify('mcpServer/startupStatus/updated', mcpFailed);
        c.notify('thread/tokenUsage/updated', { turnId: 'T0', tokenUsage: { total: { inputTokens: 900, outputTokens: 100, totalTokens: 1000 }, last: { inputTokens: 450, outputTokens: 50, totalTokens: 500 }, modelContextWindow: 200000 } });
        if (failResume) throw new Error('thread is locked by another writer');
        return resumed(p);
      },
    },
  });
  await bridge.load();
  const types = events.map((e) => e.type === 'notice' ? `notice:${e.payload.code}` : e.type);
  assert.deepEqual(types, ['session.started', 'notice:config_warning', 'notice:mcp_server_failed', 'usage.updated']);
  const config = events.find((e) => e.payload.code === 'config_warning');
  assert.match(config.payload.text, /Unknown key `modle`.*did you mean/);
  assert.deepEqual(config.payload.data, { path: '/home/u/.codex/config.toml' });
  assert.match(events.find((e) => e.payload.code === 'mcp_server_failed').payload.text, /linear didn't start: spawn linear-mcp ENOENT/);
  assert.deepEqual(events.at(-1).payload, { context: { used_tokens: 500, window_tokens: 200000 } }, 'the resumed thread\'s context');

  // A reload says the same again: it isn't shown twice. One that fails still shows what Codex said, and only that.
  bridge.forceStop();
  events.length = 0;
  failResume = true;
  configWarning.details = 'did you mean `model`? (and `effort`?)';
  message(bridge, 1);
  await flush();
  assert.equal(codex.clients.length, 2);
  assert.deepEqual(events.filter((e) => e.type === 'notice').map((e) => e.payload.code), ['config_warning'], 'only what is new');
  assert.match(events.find((e) => e.type === 'notice').payload.text, /and `effort`/);
  assert.equal(events.some((e) => e.type === 'usage.updated'), false, 'a failed load\'s frames are not the session\'s');
  const failed = events.find((e) => e.type === 'turn.completed');
  assert.match(failed.payload.failure.message, /locked by another writer/);
  assertValid(events);
});

test('Crow\'s MCP servers ride every load of the thread', async () => {
  const crow = { command: '/bin/crow-mcp', args: ['--stdio'] };
  const { bridge, codex } = makeBridge({ options: { mcpServers: { crow } } });
  await bridge.load();
  assert.deepEqual(codex.last.params('thread/start')[0].config['mcp_servers.crow'], crow);
  message(bridge, 1);
  await flush();
  runTurn(codex, 1);
  bridge.forceStop();
  message(bridge, 2);
  await flush();
  assert.deepEqual(codex.last.params('thread/resume')[0].config['mcp_servers.crow'], crow);
});

test('a message lets go of its images once Codex has its turn, and keeps only what matches the echo once the turn ended', async () => {
  let refuse = false;
  const { bridge, codex, events } = makeBridge({ answers: {
    'turn/start': (p) => {
      if (refuse) throw new Error('busy');
      return { turn: { id: `T${codex.last.params('turn/start').length}`, status: 'inProgress', items: [] } };
    },
  } });
  await bridge.load();
  const image = Buffer.alloc(1024 * 1024, 7).toString('base64');
  const withImage = (n) => bridge.handle({ op: 'message', command_id: uuid(n), content: [
    { type: 'text', text: `look ${n}` }, { type: 'image', source: { type: 'base64', media_type: 'image/png', data: image } },
  ] });
  const held = () => bridge.translator.held.messageBytes;
  assert.equal(withImage(1), null);
  await flush();
  const sent = codex.last.params('turn/start')[0].input;
  assert.ok(sent.some((i) => i.type === 'image' && i.url.length > image.length), 'Codex got the image');
  assert.ok(held() < 2000, `Codex has the turn: ${held()} bytes held`);
  codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  // One that waits keeps its image until it runs.
  withImage(2);
  await flush();
  assert.ok(held() > image.length, 'a waiting message still needs its image');
  codex.last.notify('turn/completed', { turn: { id: 'T1', status: 'completed' } });
  await flush();
  assert.equal(codex.last.params('turn/start').length, 2);
  assert.ok(held() < 2000);
  runTurn(codex, 2);
  // Once its turn ended, a message is its ids.
  assert.ok(held() < 1000, `${held()} bytes held`);
  // And one whose turn/start fails lets go too.
  refuse = true;
  withImage(3);
  await flush();
  assert.equal(events.filter((e) => e.type === 'turn.completed').at(-1).payload.status, 'failed');
  assert.ok(held() < 1500, `${held()} bytes held`);
  assert.equal(bridge.translator.held.messages, 3);
  assertValid(events);
});

test('a message waiting with no turn open shows at once, and a crash or a stop ends it visibly', async () => {
  for (const end of ['crash', 'stop']) {
    // A resumed thread: session.started came with the load (a new thread's waits for its first turn).
    const { bridge, codex, events } = makeBridge({ options: { resume: THREAD }, answers: { 'turn/start': () => new Promise(() => {}) } });
    await bridge.load();
    message(bridge, 1);
    await flush();
    message(bridge, 2);
    await flush();
    // Message 1's turn hasn't opened: message 2 waits under the turn its command id names.
    const waiting = events.filter((e) => e.payload.item_id === codexIds.item(THREAD, uuid(2)));
    assert.equal(waiting.at(-1).payload.status, 'pending', end);
    assert.equal(waiting.at(-1).payload.turn_id, codexIds.turn(uuid(2)));
    if (end === 'crash') codex.last.die('Codex app-server exited with code 1');
    else await bridge.close();
    await flush();
    const last = (n) => events.filter((e) => e.payload.item_id === codexIds.item(THREAD, uuid(n))).at(-1);
    assert.equal(last(2).payload.status, 'cancelled', `${end}: the waiting message`);
    // Message 1 never ran: a crash fails it; a stop withdraws it.
    if (end === 'crash') assert.equal(events.find((e) => e.type === 'turn.completed').payload.status, 'failed');
    else assert.equal(last(1).payload.status, 'cancelled');
    assertValid(events);
  }
});

// --- Codex's requests, steers and interrupts (crow#1871) ------------------------

/** A loaded bridge whose first message's turn, T1, Codex has started. */
async function withTurn(opts) {
  const b = makeBridge(opts);
  await b.bridge.load();
  message(b.bridge, 1);
  await flush();
  b.codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  return b;
}
const opened = (events) => events.filter((e) => e.type === 'request.opened').map((e) => e.payload);
const resolved = (events) => events.filter((e) => e.type === 'request.resolved').map((e) => e.payload);
const rowOf = (events, itemId) => events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === itemId).at(-1).payload;
const respond = (bridge, requestId, decision, extra = {}) => bridge.handle({ op: 'respond', request_id: requestId, decision, ...extra });
const commandItem = (id, status = 'inProgress') => ({ type: 'commandExecution', id, command: "/bin/zsh -lc 'rm -rf build'", cwd: '/work/acme', status, commandActions: [] });

test('a command approval waits for crowd: accept runs the command, decline lets the turn go on without it', async () => {
  const { bridge, codex, events } = await withTurn();
  const c = codex.last;
  c.notify('item/started', { turnId: 'T1', item: commandItem('call_1') });
  const amendment = { acceptWithExecpolicyAmendment: { execpolicy_amendment: ['rm', '-rf'] } };
  const first = c.ask('item/commandExecution/requestApproval', {
    threadId: THREAD, turnId: 'T1', itemId: 'call_1', command: 'rm -rf build', reason: 'Clean the build.',
    availableDecisions: ['accept', amendment, 'cancel'],
  });
  await flush();
  const [req] = opened(events);
  assert.equal(req.request_id, codexIds.request(THREAD, 'call_1'));
  assert.equal(req.turn_id, codexIds.turn('T1'));
  assert.equal(req.item_id, codexIds.item(THREAD, 'call_1'));
  assert.equal(req.kind, 'command');
  assert.equal(req.tool_name, 'shell');
  assert.equal(req.reason, 'Clean the build.\nCommand: rm -rf build');
  assert.deepEqual(req.response_capability, { type: 'live', supports_feedback: false });
  // Crow never takes Codex's amendment (a rule in the user's config); decline is always Codex's to take.
  assert.deepEqual(req.offered_decisions, ['accept', 'decline', 'cancel']);
  assert.equal(rowOf(events, req.item_id).status, 'waiting');
  assert.deepEqual(bridge.pendingRequestIds, [req.request_id]);

  assert.equal(respond(bridge, req.request_id, 'accept_for_session'), 'accept_for_session is not offered for this request');
  assert.equal(respond(bridge, req.request_id, 'accept_always'), 'accept_for_session is not offered for this request');
  assert.match(respond(bridge, req.request_id, 'maybe'), /^decision must be one of accept, accept_for_session/);
  assert.equal(respond(bridge, req.request_id, 'accept'), null);
  assert.deepEqual(await first, { decision: 'accept' });
  assert.equal(resolved(events)[0].status, 'resolved');
  assert.equal(resolved(events)[0].decision, 'accept');
  assert.equal(rowOf(events, req.item_id).status, 'running', 'an accepted command runs');
  assert.equal(bridge.pendingCount, 0);
  assert.match(respond(bridge, req.request_id, 'accept'), /no pending request/);
  c.notify('item/completed', { turnId: 'T1', item: { ...commandItem('call_1', 'completed'), exitCode: 0, aggregatedOutput: '' } });

  c.notify('item/started', { turnId: 'T1', item: commandItem('call_2') });
  const second = c.ask('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_2', command: 'rm -rf build' });
  await flush();
  const req2 = opened(events)[1];
  assert.deepEqual(req2.offered_decisions, ['accept', 'accept_for_session', 'decline', 'cancel'], 'no list: all four');
  // Codex's v2 decline takes no reason: one sent with it would be lost, so it is refused.
  assert.equal(req2.response_capability.supports_feedback, false);
  assert.equal(respond(bridge, req2.request_id, 'decline', { feedback: 'not on main' }), 'Codex takes no reason with this decline: decline it, then send your message');
  assert.equal(respond(bridge, req2.request_id, 'decline', { feedback: '  ' }), null);
  assert.deepEqual(await second, { decision: 'decline' });
  const declined = resolved(events)[1];
  assert.equal(declined.decision, 'decline');
  assert.equal(declined.feedback, undefined);
  assert.equal(rowOf(events, req2.item_id).status, 'waiting', 'declined: Codex ends it');
  c.notify('item/completed', { turnId: 'T1', item: commandItem('call_2', 'declined') });
  assert.equal(rowOf(events, req2.item_id).status, 'cancelled');

  // Whatever the request doesn't offer is refused, accept included.
  c.notify('item/started', { turnId: 'T1', item: commandItem('call_3') });
  const third = c.ask('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_3', command: 'rm -rf build', availableDecisions: ['decline'] });
  await flush();
  const req3 = opened(events)[2];
  assert.deepEqual(req3.offered_decisions, ['decline']);
  assert.equal(respond(bridge, req3.request_id, 'accept'), 'accept is not offered for this request');
  assert.equal(respond(bridge, req3.request_id, 'cancel'), 'cancel is not offered for this request');
  assert.equal(respond(bridge, req3.request_id, 'decline'), null);
  assert.deepEqual(await third, { decision: 'decline' });
  runTurn(codex, 1);
  assertValid(events);
});

test('a file-change approval holds every file of the change; accept_always is for the session', async () => {
  const { bridge, codex, events } = await withTurn();
  const c = codex.last;
  c.notify('item/started', { turnId: 'T1', item: { type: 'fileChange', id: 'call_3', status: 'inProgress', changes: [
    { path: '/work/acme/a.txt', kind: { type: 'add' }, diff: 'a\n' },
    { path: '/work/acme/b.txt', kind: { type: 'add' }, diff: 'b\n' },
  ] } });
  const asked = c.ask('item/fileChange/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_3', reason: null, grantRoot: '/work/acme' });
  await flush();
  const [req] = opened(events);
  assert.equal(req.kind, 'file_change');
  assert.equal(req.tool_name, 'apply_patch');
  assert.equal(req.blocked_path, '/work/acme');
  assert.equal(req.reason, 'It asks to write anywhere under /work/acme for the rest of the session.');
  assert.deepEqual(req.offered_decisions, ['accept', 'accept_for_session', 'decline', 'cancel']);
  const files = [codexIds.item(THREAD, 'call_3'), codexIds.file(THREAD, 'call_3', 1)];
  assert.deepEqual(files.map((id) => rowOf(events, id).status), ['waiting', 'waiting']);
  // ADR 0042 records no rule that outlives the session: always is for the session.
  assert.equal(respond(bridge, req.request_id, 'accept_always'), null);
  assert.deepEqual(await asked, { decision: 'acceptForSession' });
  assert.equal(resolved(events)[0].decision, 'accept_for_session');
  assert.deepEqual(files.map((id) => rowOf(events, id).status), ['running', 'running']);
  runTurn(codex, 1);
  assertValid(events);
});

test('a permission request grants what Codex asked, for the turn or the session; decline grants nothing, cancel interrupts', async () => {
  const permissions = { fileSystem: { write: ['/home/u/.cache/acme'] }, network: { enabled: true } };
  for (const [decision, answer] of [
    ['accept', { permissions, scope: 'turn' }],
    ['accept_for_session', { permissions, scope: 'session' }],
    ['decline', { permissions: {}, scope: 'turn' }],
    ['cancel', { permissions: {}, scope: 'turn' }],
  ]) {
    const { bridge, codex, events } = await withTurn();
    const c = codex.last;
    const asked = c.ask('item/permissions/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_p', reason: 'Cache the build.', permissions });
    await flush();
    const [req] = opened(events);
    assert.equal(req.kind, 'permission', decision);
    assert.equal(req.tool_name, 'request_permissions');
    assert.equal(req.reason, 'Cache the build. Codex asks for write access to /home/u/.cache/acme; network access.');
    assert.equal(req.blocked_path, '/home/u/.cache/acme');
    assert.equal(respond(bridge, req.request_id, decision), null);
    assert.deepEqual(await asked, answer, decision);
    await flush();
    const interrupts = c.params('turn/interrupt');
    assert.deepEqual(interrupts, decision === 'cancel' ? [{ threadId: THREAD, turnId: 'T1' }] : [], `${decision}: Codex has no cancel here, so the bridge interrupts`);
    runTurn(codex, 1);
    assertValid(events);
  }
});

test('a question is answered per question id, a secret answer kept out of the contract; decline answers nothing, cancel interrupts', async () => {
  const questions = [
    { id: 'env', header: 'Target', question: 'Which environment?', isOther: true, isSecret: false, options: [{ label: 'staging', description: 'The shared one' }, { label: 'prod', description: '' }] },
    { id: 'token', header: 'Token', question: 'Deploy token?', isOther: false, isSecret: true, options: null },
  ];
  const ask = (c) => c.ask('item/tool/requestUserInput', { threadId: THREAD, turnId: 'T1', itemId: 'call_q', questions, isBlocking: true, autoResolutionMs: null });
  {
    const { bridge, codex, events } = await withTurn();
    const asked = ask(codex.last);
    await flush();
    const [req] = opened(events);
    assert.equal(req.kind, 'user_input');
    assert.equal(req.tool_name, 'request_user_input');
    assert.equal(req.offered_decisions, undefined);
    assert.equal(req.item_id, undefined, 'Codex makes no item for a question');
    assert.deepEqual(req.questions, [
      { id: 'env', header: 'Target', question: 'Which environment?', multi_select: false, options: [{ label: 'staging', description: 'The shared one' }, { label: 'prod' }] },
      { id: 'token', header: 'Token', question: 'Deploy token?', multi_select: false, options: [] },
    ]);
    assert.equal(respond(bridge, req.request_id, 'accept', { answers: { env: 'staging' } }), 'unanswered: Deploy token?');
    assert.equal(respond(bridge, req.request_id, 'accept', { answers: 'staging' }), 'answers must be an object');
    // By id or by the question's text.
    assert.equal(respond(bridge, req.request_id, 'accept', { answers: { 'Which environment?': ['staging'], token: 'sk-citadel-TESTTESTTEST' } }), null);
    assert.deepEqual(await asked, { answers: { env: { answers: ['staging'] }, token: { answers: ['sk-citadel-TESTTESTTEST'] } } });
    const done = resolved(events)[0];
    assert.deepEqual(done.answers, { env: ['staging'] });
    assert.equal(done.decision, undefined, 'an answered question records its answers');
    assert.equal(JSON.stringify(events).includes('sk-citadel-TESTTESTTEST'), false);
    runTurn(codex, 1);
    assertValid(events);
  }
  for (const decision of ['decline', 'cancel']) {
    const { bridge, codex, events } = await withTurn();
    const asked = ask(codex.last);
    await flush();
    assert.equal(respond(bridge, opened(events)[0].request_id, decision), null);
    assert.deepEqual(await asked, { answers: {} });
    assert.equal(resolved(events)[0].decision, decision);
    assert.equal(codex.last.params('turn/interrupt').length, decision === 'cancel' ? 1 : 0, decision);
    runTurn(codex, 1);
    assertValid(events);
  }
});

test('an MCP form is accepted with the operator\'s answers, else its defaults; a tool approval can be for the session; a URL is cancelled', async () => {
  const { bridge, codex, events } = await withTurn();
  const c = codex.last;
  c.notify('item/started', { turnId: 'T1', item: { type: 'mcpToolCall', id: 'call_m', server: 'linear', tool: 'pick_team', status: 'inProgress', arguments: {} } });
  const form = {
    type: 'object', required: ['team', 'count'],
    properties: {
      team: { type: 'string', title: 'Team', description: 'Which team?', enum: ['platform', 'web'], enumNames: ['Platform', 'Web'] },
      count: { type: 'integer', title: 'How many' },
      urgent: { type: 'boolean', default: false },
      labels: { type: 'array', items: { enum: ['bug', 'chore'] } },
    },
  };
  const first = c.ask('mcpServer/elicitation/request', { threadId: THREAD, turnId: 'T1', serverName: 'linear', mode: 'form', _meta: null, message: 'Pick a team.', requestedSchema: form });
  await flush();
  const [req] = opened(events);
  assert.equal(req.request_id, codexIds.request(THREAD, 'call_m', 'elicitation-1'));
  assert.equal(req.kind, 'mcp_elicitation');
  assert.equal(req.tool_name, 'mcp__linear__pick_team', 'named as the call it holds up');
  assert.equal(req.item_id, codexIds.item(THREAD, 'call_m'));
  assert.equal(req.reason, 'Pick a team.', 'the fields carry the defaults');
  assert.deepEqual(req.offered_decisions, ['decline', 'cancel'], 'no one-click accept: the form needs answers');
  assert.deepEqual(req.questions.map((q) => [q.id, q.question, q.multi_select, q.options.map((o) => o.label)]), [
    ['team', 'Which team?', false, ['Platform', 'Web']],
    ['count', 'How many', false, []],
    ['urgent', 'urgent', false, ['Yes', 'No']],
    ['labels', 'labels', true, ['bug', 'chore']],
  ]);
  // A field's default comes as the answer that sends it, so the card fills it
  // in, and a field the form needs says so.
  assert.deepEqual(req.questions.map((q) => q.default), [undefined, undefined, ['No'], undefined]);
  assert.deepEqual(req.questions.map((q) => q.required), [true, true, undefined, undefined]);
  assert.equal(respond(bridge, req.request_id, 'accept_for_session', { answers: { team: 'Web', count: '2' } }), 'accept_for_session is not offered for this request');
  assert.equal(respond(bridge, req.request_id, 'accept', { answers: { team: 'Mobile', count: '2' } }), 'team: pick one of Platform, Web');
  assert.equal(respond(bridge, req.request_id, 'accept', { answers: { team: 'Web', count: '2.5' } }), 'count: "2.5" isn\'t an integer');
  assert.equal(respond(bridge, req.request_id, 'accept', { answers: { team: 'Web' } }), 'answer count: the form needs it');
  assert.equal(respond(bridge, req.request_id, 'accept', { answers: { team: 'Web', count: '2', labels: ['bug'] } }), null);
  assert.deepEqual(await first, { action: 'accept', content: { team: 'web', count: 2, urgent: false, labels: ['bug'] } });
  // What was sent is recorded, the default included.
  assert.deepEqual(resolved(events)[0].answers, { team: ['Web'], count: ['2'], urgent: ['No'], labels: ['bug'] });
  assert.equal(rowOf(events, req.item_id).status, 'running');

  // Codex's own MCP tool approval: a form with nothing to fill, which may be allowed for the session.
  const approval = c.ask('mcpServer/elicitation/request', { threadId: THREAD, turnId: 'T1', serverName: 'linear', mode: 'form', message: 'Allow create_issue?',
    _meta: { codex_approval_kind: 'mcp_tool_call', persist: ['session', 'always'], tool_name: 'create_issue', tool_params: { title: 'x' } },
    requestedSchema: { type: 'object', properties: {} } });
  await flush();
  const req2 = opened(events)[1];
  // Its call hasn't started: it is the turn's.
  assert.equal(req2.request_id, codexIds.request(THREAD, 'T1', 'elicitation-2'));
  assert.equal(req2.tool_name, 'mcp__linear__create_issue');
  assert.equal(req2.item_id, undefined);
  assert.deepEqual(req2.offered_decisions, ['accept', 'accept_for_session', 'decline', 'cancel']);
  assert.equal(req2.questions, undefined);
  assert.equal(respond(bridge, req2.request_id, 'accept_always'), null);
  assert.deepEqual(await approval, { action: 'accept', content: {}, _meta: { persist: 'session' } });

  // A URL Crow can't open: Codex gets cancel either way (a decline would deny the site for the thread).
  const urlParams = { threadId: THREAD, turnId: 'T1', serverName: 'linear', mode: 'url', _meta: null, message: 'Sign in to Linear.', url: 'https://linear.example/auth', elicitationId: 'e1' };
  const url = c.ask('mcpServer/elicitation/request', urlParams);
  await flush();
  const req3 = opened(events)[2];
  assert.deepEqual(req3.offered_decisions, ['decline', 'cancel']);
  assert.equal(req3.reason, 'Sign in to Linear. https://linear.example/auth');
  assert.equal(respond(bridge, req3.request_id, 'accept'), 'accept is not offered for this request');
  assert.equal(respond(bridge, req3.request_id, 'accept_for_session'), 'accept_for_session is not offered for this request');
  assert.equal(respond(bridge, req3.request_id, 'decline'), null);
  assert.deepEqual(await url, { action: 'cancel' });
  assert.equal(resolved(events)[2].decision, 'decline');
  // Declined: the turn goes on, and still takes a steer.
  assert.deepEqual(c.params('turn/interrupt'), []);
  bridge.handle({ op: 'message', command_id: uuid(5), text: 'skip Linear', mode: 'steer' });
  await flush();
  assert.equal(c.params('turn/steer').length, 1);

  // Codex's own cancel of an elicitation only skips it: Cancel's "stops the turn" is the bridge's interrupt.
  const again = c.ask('mcpServer/elicitation/request', { ...urlParams, elicitationId: 'e2' });
  await flush();
  assert.equal(respond(bridge, opened(events)[3].request_id, 'cancel'), null);
  assert.deepEqual(await again, { action: 'cancel' });
  assert.deepEqual(c.params('turn/interrupt'), [{ threadId: THREAD, turnId: 'T1' }]);
  runTurn(codex, 1);
  assertValid(events);
});

test('Cancel stops the turn that asked: a subagent\'s, never the session\'s turn in its place', async () => {
  const { bridge, codex, events } = await withTurn();
  const c = codex.last;
  const CHILD = '019f3b2a-0000-7000-8000-0000000000ef';
  c.notify('item/started', { turnId: 'T1', item: { type: 'collabAgentToolCall', id: 'call_spawn', tool: 'spawnAgent', status: 'inProgress', senderThreadId: THREAD, receiverThreadIds: [CHILD], prompt: 'Tidy up.', agentsStates: {} } });
  c.notify('turn/started', { threadId: CHILD, turn: { id: 'CT1', status: 'inProgress' } });
  const interrupts = () => c.params('turn/interrupt');
  const lastOpened = () => opened(events).at(-1).request_id;

  // The subagent's command: Codex's own cancel stops the subagent's turn, and the session's goes on.
  c.notify('item/started', { threadId: CHILD, turnId: 'CT1', item: commandItem('c_cmd') });
  const sub = c.ask('item/commandExecution/requestApproval', { threadId: CHILD, turnId: 'CT1', itemId: 'c_cmd', command: 'rm -rf build' });
  await flush();
  assert.equal(respond(bridge, lastOpened(), 'cancel'), null);
  assert.deepEqual(await sub, { decision: 'cancel' });
  assert.deepEqual(interrupts(), [], 'Codex stops it itself');
  bridge.handle({ op: 'message', command_id: uuid(2), text: 'and the docs', mode: 'steer' });
  await flush();
  assert.equal(c.params('turn/steer').length, 1, 'the session\'s turn still takes a steer');
  c.notify('item/started', { turnId: 'T1', item: { type: 'userMessage', id: 'um_2', clientId: uuid(2), content: [{ type: 'text', text: 'and the docs' }] } });

  // The session's own command: Codex's cancel stops this turn, so a steer waits for the next.
  c.notify('item/started', { turnId: 'T1', item: commandItem('call_1') });
  const own = c.ask('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_1', command: 'rm -rf build' });
  await flush();
  assert.equal(respond(bridge, lastOpened(), 'cancel'), null);
  assert.deepEqual(await own, { decision: 'cancel' });
  bridge.handle({ op: 'message', command_id: uuid(3), text: 'then this', mode: 'steer' });
  await flush();
  assert.equal(c.params('turn/steer').length, 1);
  assert.equal(rowOf(events, codexIds.item(THREAD, uuid(3))).delivery, 'queue');
  c.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  await flush();

  // T2 runs the waiting message; the subagent, still at work from T1, asks: Cancel stops its turn, not T2.
  assert.equal(c.params('turn/start').at(-1).clientUserMessageId, uuid(3));
  c.notify('turn/started', { turn: { id: 'T2', status: 'inProgress' } });
  const perm = c.ask('item/permissions/requestApproval', { threadId: CHILD, turnId: 'CT1', itemId: 'c_p', permissions: { network: { enabled: true } } });
  await flush();
  assert.equal(respond(bridge, lastOpened(), 'cancel'), null);
  assert.deepEqual(await perm, { permissions: {}, scope: 'turn' });
  await flush();
  assert.deepEqual(interrupts(), [{ threadId: CHILD, turnId: 'CT1' }]);
  assert.equal(bridge.translator.interruptRequestedNow, false, 'T2 isn\'t being stopped');
  c.notify('turn/completed', { turn: { id: 'T2', status: 'completed' } });
  await flush();

  // With no turn of the session open, and an elicitation that names no turn: still the subagent's.
  const ask = c.ask('mcpServer/elicitation/request', { threadId: CHILD, turnId: null, serverName: 'linear', mode: 'url', _meta: null, message: 'Sign in.', url: 'https://linear.example/auth' });
  await flush();
  assert.equal(respond(bridge, lastOpened(), 'cancel'), null);
  assert.deepEqual(await ask, { action: 'cancel' });
  await flush();
  assert.deepEqual(interrupts(), [{ threadId: CHILD, turnId: 'CT1' }, { threadId: CHILD, turnId: 'CT1' }]);
  c.notify('turn/completed', { threadId: CHILD, turn: { id: 'CT1', status: 'interrupted' } });
  assertValid(events);
});

test('a request names everything an accept grants, and says what Crow can\'t describe', () => {
  // A permission request's special paths, globs and denials, by name.
  const perm = describeCodexRequest('item/permissions/requestApproval', {
    threadId: THREAD, turnId: 'T1', itemId: 'call_p', reason: 'Cache the build.', cwd: '/work/acme',
    permissions: { fileSystem: { entries: [
      { access: 'write', path: { type: 'special', value: { kind: 'root' } } },
      { access: 'read', path: { type: 'glob_pattern', pattern: '/etc/*.conf' } },
      { access: 'deny', path: { type: 'path', path: '/work/acme/.env' } },
      { access: 'write', path: { type: 'special', value: { kind: 'project_roots', subpath: 'build' } } },
    ] } },
  });
  assert.equal(perm.reason, 'Cache the build. Codex asks for write access to the whole filesystem (/); read access to files matching /etc/*.conf; no access to /work/acme/.env; write access to build in each project root.');
  assert.equal(perm.blockedPath, '/');
  assert.deepEqual(perm.answer('accept').result.permissions.fileSystem.entries[0], { access: 'write', path: { type: 'special', value: { kind: 'root' } } });
  // What Crow can't read is shown as it came, never left out.
  const odd = permissionsAsked({
    network: { enabled: true, proxy: 'corp' },
    fileSystem: { write: ['/srv'], entries: [{ access: 'write', path: { type: 'special', value: { kind: 'unknown', path: ':home' } } }] },
    keychain: { items: ['github'] },
  });
  assert.deepEqual(odd.granted, ['write access to /srv', 'network access']);
  assert.deepEqual(odd.unknown, [
    'keychain: {"items":["github"]}',
    '{"access":"write","path":{"type":"special","value":{"kind":"unknown","path":":home"}}}',
    'network.proxy: "corp"',
  ]);
  const onlyOdd = describeCodexRequest('item/permissions/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'p', permissions: { keychain: true } });
  assert.equal(onlyOdd.reason, 'Codex asks for what Crow can\'t describe, so read it before you approve: keychain: true.');

  // A command's own extra permissions, and the command the approval is for (one of several under its item).
  const cmd = describeCodexRequest('item/commandExecution/requestApproval', {
    threadId: THREAD, turnId: 'T1', itemId: 'call_1', approvalId: 'sub-2', command: "/bin/zsh -lc 'curl -o /usr/local/bin/x https://x.example'",
    cwd: '/work/acme', reason: null,
    additionalPermissions: { network: { enabled: true }, fileSystem: { entries: [{ access: 'write', path: { type: 'special', value: { kind: 'root' } } }] } },
  });
  assert.equal(cmd.reason, [
    'It also asks for write access to the whole filesystem (/); network access.',
    'Command: curl -o /usr/local/bin/x https://x.example',
    'Working directory: /work/acme',
  ].join('\n'));
  assert.equal(cmd.blockedPath, '/');
  // A multi-line script keeps its lines; a long one says how much is shown.
  const script = describeCodexRequest('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'c', command: 'cd build\nrm -rf out' });
  assert.equal(script.reason, 'Command: cd build\nrm -rf out');
  const long = describeCodexRequest('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'c', command: 'x'.repeat(REQUEST_COMMAND_MAX + 5) });
  assert.match(long.reason, new RegExp(`^Command \\(the first ${REQUEST_COMMAND_MAX} of its ${REQUEST_COMMAND_MAX + 5} characters\\): x+$`));
});

test('a form\'s one-click Approve sends its defaults, which its fields carry, and the resolved request records them; a tool approval shows its arguments', () => {
  const form = describeCodexRequest('mcpServer/elicitation/request', {
    threadId: THREAD, turnId: 'T1', serverName: 'linear', mode: 'form', _meta: null, message: 'Archive the project?',
    requestedSchema: { type: 'object', required: ['scope', 'purge'], properties: {
      scope: { type: 'string', enum: ['all', 'closed'], enumNames: ['Every issue', 'Closed issues'], default: 'all' },
      purge: { type: 'boolean', default: true },
    } },
  });
  assert.deepEqual(form.offered, ['accept', 'decline', 'cancel']);
  // The fields carry the defaults, so the reason doesn't repeat them: a line
  // there would go on saying so whatever the operator picks (crow#1873 review).
  assert.equal(form.reason, 'Archive the project?');
  assert.deepEqual(form.questions.map((q) => [q.id, q.default, q.required]), [['scope', ['Every issue'], true], ['purge', ['Yes'], true]]);
  const sent = form.answer('accept', {});
  assert.deepEqual(sent.result, { action: 'accept', content: { scope: 'all', purge: true } });
  assert.deepEqual(sent.answers, { scope: ['Every issue'], purge: ['Yes'] });
  // A default no field can carry is still named.
  const odd = describeCodexRequest('mcpServer/elicitation/request', {
    threadId: THREAD, turnId: 'T1', serverName: 'linear', mode: 'form', message: 'Anything to add?',
    requestedSchema: { type: 'object', properties: { note: { type: 'string' }, meta: { type: 'string', default: { a: 1 } } } },
  });
  assert.equal(odd.reason, 'Anything to add?\nA field you leave unanswered gets its default: meta = {"a":1}.');
  assert.deepEqual(odd.questions.map((q) => [q.id, q.default, q.required]), [['note', undefined, undefined], ['meta', undefined, undefined]]);
  // Codex's MCP tool approval: the call it allows, with its arguments.
  const tool = describeCodexRequest('mcpServer/elicitation/request', {
    threadId: THREAD, turnId: 'T1', serverName: 'linear', mode: 'form', message: 'Allow create_issue?',
    _meta: { codex_approval_kind: 'mcp_tool_call', persist: ['session'], tool_name: 'create_issue', tool_params: { title: 'Purge old builds', team: 'Web' } },
    requestedSchema: { type: 'object', properties: {} },
  });
  assert.equal(tool.reason, 'Allow create_issue?\nArguments: {"title":"Purge old builds","team":"Web"}');
  assert.equal(tool.answer('accept', {}).answers, undefined, 'nothing filled in, nothing to record');
});

test('the legacy approvals show what the v2 ones do: the script with its lines, its directory, and a grant for the session', () => {
  const exec = describeCodexRequest('execCommandApproval', {
    conversationId: THREAD, callId: 'call_l', command: ['/bin/bash', '-lc', 'cd build\nmake clean'], cwd: '/work/acme', parsedCmd: [],
  });
  assert.equal(exec.reason, 'Command: cd build\nmake clean\nWorking directory: /work/acme');
  const argv = describeCodexRequest('execCommandApproval', { conversationId: THREAD, callId: 'c', command: ['git', 'commit', '-m', "it's done"], cwd: '/w' });
  assert.equal(argv.reason, "Command: git commit -m 'it'\\''s done'\nWorking directory: /w");
  const patch = describeCodexRequest('applyPatchApproval', {
    conversationId: THREAD, callId: 'c', fileChanges: { '/srv/app/a.txt': { type: 'add', content: 'a' } }, reason: null, grantRoot: '/srv/app',
  });
  assert.equal(patch.reason, 'Files: /srv/app/a.txt\nIt asks to write anywhere under /srv/app for the rest of the session.');
  assert.equal(patch.blockedPath, '/srv/app');
});

test('a stdin or subcommand approval is about a command already running: its row and its task stay running, whatever the answer', async () => {
  const { bridge, codex, events } = await withTurn();
  const c = codex.last;
  const dev = codexIds.item(THREAD, 'call_dev');
  c.notify('item/started', { turnId: 'T1', item: { ...commandItem('call_dev'), command: "/bin/zsh -lc 'npm run dev'" } });
  c.notify('item/commandExecution/outputDelta', { turnId: 'T1', itemId: 'call_dev', delta: 'ready on :3000\n' });
  const stdin = c.ask('item/commandExecution/requestApproval', {
    threadId: THREAD, turnId: 'T1', itemId: 'call_dev', approvalId: 'stdin-1', kind: 'writeStdin', command: 'npm run dev',
    availableDecisions: ['accept', 'decline', 'cancel'],
  });
  await flush();
  const req = opened(events)[0];
  assert.equal(req.item_id, dev);
  assert.equal(req.tool_name, 'write_stdin');
  assert.equal(req.command, 'npm run dev', 'the running process it writes to (crow#1873)');
  assert.equal(rowOf(events, dev).status, 'running', 'the process runs: nothing holds it');
  assert.equal(respond(bridge, req.request_id, 'decline'), null);
  assert.deepEqual(await stdin, { decision: 'decline' });
  assert.equal(rowOf(events, dev).status, 'running');

  // A subcommand's approval (an approvalId under the running item), left unanswered as the turn is interrupted.
  const sub = c.ask('item/commandExecution/requestApproval', {
    threadId: THREAD, turnId: 'T1', itemId: 'call_dev', approvalId: 'sub-1', command: 'curl https://x.example',
  });
  await flush();
  assert.equal(rowOf(events, dev).status, 'running');
  assert.equal(opened(events)[1].item_id, dev);
  assert.equal(opened(events)[1].command, 'curl https://x.example', 'the subcommand asked about, not its item\'s (crow#1873)');
  c.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  assert.deepEqual(await sub, { decision: 'cancel' });
  assert.equal(resolved(events)[1].status, 'cancelled');
  assert.equal(rowOf(events, dev).status, 'running', 'still running past its turn');
  assert.deepEqual(crowdLiveTasks(events), [dev], 'crowd and the idle stop still wait for it');
  assertValid(events);
});

test('Cancel on the session\'s own command is watched as Stop is: no end within 10 s offers Force stop', async () => {
  for (const ends of [false, true]) {
    const { bridge, codex, events, clock } = await withTurn();
    const c = codex.last;
    c.notify('item/started', { turnId: 'T1', item: commandItem('call_1') });
    const asked = c.ask('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_1', command: 'rm -rf build' });
    await flush();
    assert.equal(respond(bridge, opened(events)[0].request_id, 'cancel'), null);
    assert.deepEqual(await asked, { decision: 'cancel' });
    if (ends) c.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
    clock.advance(10_000);
    const late = events.filter((e) => e.payload.code === 'interrupt_unresponsive');
    assert.equal(late.length, ends ? 0 : 1, ends ? 'it ended in time' : 'Codex didn\'t stop the turn');
    if (!ends) assert.equal(late[0].payload.turn_id, codexIds.turn('T1'));
    assertValid(events);
  }
});

test('the legacy approvals take a reason with a decline: the operator\'s feedback, else Crow\'s', async () => {
  const cases = [
    ['execCommandApproval', 'decline', { feedback: 'use make clean' }, { decision: { denied: { rejection: 'use make clean' } } }, 'use make clean'],
    ['execCommandApproval', 'decline', {}, { decision: { denied: { rejection: 'The operator declined this.' } } }, undefined],
    ['execCommandApproval', 'accept', {}, { decision: 'approved' }, undefined],
    ['applyPatchApproval', 'accept_for_session', {}, { decision: 'approved_for_session' }, undefined],
    ['applyPatchApproval', 'cancel', {}, { decision: 'abort' }, undefined],
  ];
  for (const [method, decision, extra, answer, feedback] of cases) {
    const { bridge, codex, events } = await withTurn();
    const params = method === 'execCommandApproval'
      ? { conversationId: THREAD, callId: 'call_l', approvalId: null, command: ['rm', '-rf', 'build'], cwd: '/work/acme', reason: null, parsedCmd: [] }
      : { conversationId: THREAD, callId: 'call_l', fileChanges: { '/work/acme/a.txt': { type: 'add', content: 'a' } }, reason: 'Write a.', grantRoot: null };
    const asked = codex.last.ask(method, params);
    await flush();
    const [req] = opened(events);
    assert.equal(req.turn_id, codexIds.turn('T1'), `${method}: in the open turn`);
    assert.equal(req.response_capability.supports_feedback, true);
    assert.equal(req.reason, method === 'execCommandApproval' ? 'Command: rm -rf build\nWorking directory: /work/acme' : 'Write a. Files: /work/acme/a.txt');
    assert.equal(respond(bridge, req.request_id, decision, extra), null);
    assert.deepEqual(await asked, answer, `${method} ${decision}`);
    assert.equal(resolved(events)[0].feedback, feedback);
    runTurn(codex, 1);
    assertValid(events);
  }
  // One left open ends with its turn, though Codex named no turn.
  const { codex, events } = await withTurn();
  const asked = codex.last.ask('execCommandApproval', { conversationId: THREAD, callId: 'call_l', command: ['ls'], cwd: '/work/acme', parsedCmd: [] });
  await flush();
  codex.last.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  assert.deepEqual(await asked, { decision: 'abort' });
  assert.equal(resolved(events)[0].status, 'cancelled');
});

test('a request ends unanswered when Codex resolves it, its turn ends, or the app-server goes; one Crow can\'t answer is refused', async () => {
  {
    const { bridge, codex, events } = await withTurn();
    const c = codex.last;
    c.notify('item/started', { turnId: 'T1', item: commandItem('call_1') });
    const asked = c.ask('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_1', command: 'ls' }, { id: 7 });
    await flush();
    c.resolveRequest(7);
    assert.deepEqual(await asked, { decision: 'cancel' });
    assert.equal(resolved(events)[0].status, 'cancelled');
    assert.equal(bridge.pendingCount, 0);
    assert.match(respond(bridge, opened(events)[0].request_id, 'accept'), /no pending request/);
    runTurn(codex, 1);
    assertValid(events);
  }
  {
    // Codex completes an interrupted turn before it resolves the request: the request ends first.
    const { codex, events } = await withTurn();
    const c = codex.last;
    c.notify('item/started', { turnId: 'T1', item: commandItem('call_1') });
    const asked = c.ask('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_1', command: 'ls' });
    await flush();
    c.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
    assert.deepEqual(await asked, { decision: 'cancel' });
    const types = events.map((e) => e.type);
    assert.ok(types.indexOf('request.resolved') < types.indexOf('turn.completed'), 'the request closes before its turn');
    assert.equal(rowOf(events, codexIds.item(THREAD, 'call_1')).status, 'cancelled', 'it never ran');
    assertValid(events);
  }
  for (const end of ['force stop', 'close', 'crash']) {
    const { bridge, codex, events } = await withTurn();
    const c = codex.last;
    const asked = c.ask('item/permissions/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_p', permissions: { network: { enabled: true } } });
    await flush();
    if (end === 'force stop') bridge.forceStop();
    else if (end === 'close') await bridge.close();
    else c.die('Codex app-server exited with code 1');
    assert.deepEqual(await asked, { permissions: {}, scope: 'turn' }, end);
    assert.equal(resolved(events)[0].status, 'cancelled', end);
    assert.equal(bridge.pendingCount, 0);
    assertValid(events);
  }
  {
    const { codex, events } = await withTurn();
    await assert.rejects(async () => codex.last.ask('item/tool/call', { threadId: THREAD, turnId: 'T1', callId: 'c', tool: 'x', arguments: {} }),
      (e) => e.code === RPC_ERRORS.METHOD_NOT_FOUND);
    assert.equal(events.find((e) => e.payload.code === 'request_unsupported').payload.data.method, 'item/tool/call');
    assert.equal(opened(events).length, 0);
  }
});

test('a steer goes into the running turn and is its own once Codex echoes it', async () => {
  const { bridge, codex, events } = await withTurn();
  const c = codex.last;
  assert.equal(bridge.handle({ op: 'message', command_id: uuid(2), text: 'also run the linter', mode: 'steer' }), null);
  await flush();
  assert.deepEqual(c.params('turn/steer'), [{
    threadId: THREAD, expectedTurnId: 'T1', input: [{ type: 'text', text: 'also run the linter', text_elements: [] }], clientUserMessageId: uuid(2),
  }]);
  const steerId = codexIds.item(THREAD, uuid(2));
  assert.equal(rowOf(events, steerId).delivery, 'steer');
  assert.equal(rowOf(events, steerId).status, 'pending');
  assert.equal(bridge.waitingMessages, 1);
  c.notify('item/started', { turnId: 'T1', item: { type: 'userMessage', id: 'um_2', clientId: uuid(2), content: [{ type: 'text', text: 'also run the linter' }] } });
  assert.equal(rowOf(events, steerId).status, 'completed');
  assert.equal(rowOf(events, steerId).turn_id, codexIds.turn('T1'));
  assert.equal(bridge.waitingMessages, 0);
  runTurn(codex, 1);
  await flush();
  assert.equal(c.params('turn/start').length, 1, 'a steer Codex took starts no turn');
  assertValid(events);
});

test('a steer Codex refuses, or doesn\'t take before its turn ends, runs as the next turn, in the order sent', async () => {
  let refuse = true;
  const { bridge, codex, events } = await withTurn({ answers: {
    'turn/steer': () => { if (refuse) { refuse = false; throw new Error('expected turn mismatch'); } return { turnId: 'T1' }; },
  } });
  const c = codex.last;
  bridge.handle({ op: 'message', command_id: uuid(2), text: 'first', mode: 'steer' });
  await flush();
  bridge.handle({ op: 'message', command_id: uuid(3), text: 'second', mode: 'steer' });
  await flush();
  assert.equal(c.params('turn/steer').length, 2);
  const row = (n) => rowOf(events, codexIds.item(THREAD, uuid(n)));
  assert.equal(row(2).delivery, 'queue', 'refused: it waits');
  assert.equal(row(2).turn_id, codexIds.turn(uuid(2)));
  assert.equal(row(3).delivery, 'steer');
  // Codex ends the turn without echoing the second: it is no part of T1.
  c.notify('turn/completed', { turn: { id: 'T1', status: 'completed' } });
  await flush();
  assert.equal(row(3).delivery, 'queue');
  assert.equal(row(3).status, 'pending');
  const starts = c.params('turn/start');
  assert.deepEqual(starts.slice(1).map((p) => p.clientUserMessageId), [uuid(2)], 'the first sent runs first');
  runTurn(codex, 2);
  await flush();
  assert.deepEqual(c.params('turn/start').slice(1).map((p) => p.clientUserMessageId), [uuid(2), uuid(3)]);
  runTurn(codex, 3);
  assertValid(events);
});

test('a steer with no turn running starts one; one sent while the turn is being interrupted waits for the next', async () => {
  const { bridge, codex, events } = makeBridge();
  await bridge.load();
  bridge.handle({ op: 'message', command_id: uuid(1), text: 'go', mode: 'steer' });
  await flush();
  assert.equal(codex.last.params('turn/start').length, 1);
  assert.equal(codex.last.params('turn/steer').length, 0);
  codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  bridge.handle({ op: 'interrupt' });
  bridge.handle({ op: 'message', command_id: uuid(2), text: 'then this', mode: 'steer' });
  await flush();
  assert.equal(codex.last.params('turn/steer').length, 0, 'an interrupted turn takes no steer');
  assert.equal(rowOf(events, codexIds.item(THREAD, uuid(2))).delivery, 'queue');
  codex.last.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  await flush();
  assert.equal(codex.last.params('turn/start').at(-1).clientUserMessageId, uuid(2));
  runTurn(codex, 2);
  assertValid(events);
});

test('an interrupt reaches the turn and the subagent turns it launched', async () => {
  const { bridge, codex, events, clock } = await withTurn();
  const c = codex.last;
  const CHILD = '019f3b2a-0000-7000-8000-0000000000dd';
  c.notify('item/started', { turnId: 'T1', item: { type: 'collabAgentToolCall', id: 'call_spawn', tool: 'spawnAgent', status: 'inProgress', senderThreadId: THREAD, receiverThreadIds: [CHILD], prompt: 'Look around.', agentsStates: {} } });
  c.notify('turn/started', { threadId: CHILD, turn: { id: 'CT1', status: 'inProgress' } });
  assert.equal(bridge.handle({ op: 'interrupt' }), null);
  await flush();
  assert.deepEqual(c.params('turn/interrupt'), [{ threadId: THREAD, turnId: 'T1' }, { threadId: CHILD, turnId: 'CT1' }]);
  c.notify('turn/completed', { threadId: CHILD, turn: { id: 'CT1', status: 'interrupted' } });
  c.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  assert.equal(events.find((e) => e.type === 'turn.completed').payload.status, 'interrupted');
  clock.advance(30_000);
  assert.equal(events.some((e) => e.payload.code === 'interrupt_unresponsive'), false, 'it stopped in time');

  // T2 wakes the subagent with a follow-up: its turn runs for T2, so Stop reaches it too.
  message(bridge, 2);
  await flush();
  c.notify('turn/started', { turn: { id: 'T2', status: 'inProgress' } });
  c.notify('turn/started', { threadId: CHILD, turn: { id: 'CT2', status: 'inProgress' } });
  bridge.handle({ op: 'interrupt' });
  await flush();
  assert.deepEqual(c.params('turn/interrupt').slice(2), [{ threadId: THREAD, turnId: 'T2' }, { threadId: CHILD, turnId: 'CT2' }]);
  c.notify('turn/completed', { turn: { id: 'T2', status: 'interrupted' } });

  // One still at work after its turn ended is background work: Stop in T3 leaves it running.
  message(bridge, 3);
  await flush();
  c.notify('turn/started', { turn: { id: 'T3', status: 'inProgress' } });
  bridge.handle({ op: 'interrupt' });
  await flush();
  assert.deepEqual(c.params('turn/interrupt').slice(4), [{ threadId: THREAD, turnId: 'T3' }]);
  c.notify('turn/completed', { turn: { id: 'T3', status: 'interrupted' } });
  c.notify('turn/completed', { threadId: CHILD, turn: { id: 'CT2', status: 'completed' } });
  assertValid(events);
});

test('an interrupt Codex doesn\'t confirm within 10 s says so once, and Force stop ends it', async () => {
  const { bridge, codex, events, clock } = await withTurn();
  bridge.handle({ op: 'interrupt' });
  await flush();
  bridge.handle({ op: 'interrupt' });
  clock.advance(9_999);
  assert.equal(events.some((e) => e.payload.code === 'interrupt_unresponsive'), false);
  clock.advance(1);
  const notices = events.filter((e) => e.payload.code === 'interrupt_unresponsive');
  assert.equal(notices.length, 1, 'a second interrupt doesn\'t restart the watch');
  assert.equal(notices[0].payload.level, 'warning');
  assert.equal(notices[0].payload.turn_id, codexIds.turn('T1'));
  assert.match(notices[0].payload.text, /did not stop within 10 s.*Force stop/);
  assert.equal(bridge.forceStop(), true);
  assert.equal(codex.clients[0].retired, 'force stopped');
  assert.equal(events.find((e) => e.type === 'turn.completed').payload.status, 'interrupted');
  assertValid(events);
});

test('an interrupt that loses the race with the turn\'s end is no failure; one sent before Codex names the turn goes once it does', async () => {
  {
    const { bridge, codex, events } = await withTurn({ answers: {
      'turn/interrupt': () => { throw new Error('no active turn to interrupt'); },
    } });
    bridge.handle({ op: 'interrupt' });
    codex.last.notify('turn/completed', { turn: { id: 'T1', status: 'completed' } });
    await flush();
    assert.equal(events.some((e) => e.payload.code === 'interrupt_failed'), false);
    assertValid(events);
  }
  {
    const { bridge, codex, events } = await withTurn({ answers: {
      'turn/interrupt': () => { throw new Error('thread busy'); },
    } });
    bridge.handle({ op: 'interrupt' });
    await flush();
    assert.match(events.find((e) => e.payload.code === 'interrupt_failed').payload.text, /thread busy/);
    runTurn(codex, 1);
    assertValid(events);
  }
  {
    let answer;
    const { bridge, codex, events } = makeBridge({ answers: { 'turn/start': () => new Promise((resolve) => { answer = resolve; }) } });
    await bridge.load();
    message(bridge, 1);
    await flush();
    assert.equal(bridge.starting, true);
    assert.equal(bridge.handle({ op: 'interrupt' }), null);
    assert.equal(codex.last.params('turn/interrupt').length, 0);
    answer({ turn: { id: 'T1', status: 'inProgress', items: [] } });
    await flush();
    assert.deepEqual(codex.last.params('turn/interrupt'), [{ threadId: THREAD, turnId: 'T1' }]);
    codex.last.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
    assertValid(events);
  }
});

test('bridge commands: a respond has nothing to answer, and a bad message is refused', async () => {
  const { bridge } = makeBridge();
  await bridge.load();
  assert.match(bridge.handle({ op: 'respond', request_id: 'r1' }), /no pending request r1/);
  assert.equal(bridge.handle({ op: 'message', command_id: 'nope', text: 'x' }), 'command_id must be a UUID');
  assert.equal(bridge.handle({ op: 'message', command_id: uuid(9), text: 'x', mode: 'later' }), 'mode must be start, steer or queue');
  assert.equal(bridge.handle({ op: 'interrupt' }), null);
  await bridge.close();
  assert.equal(bridge.handle({ op: 'message', command_id: uuid(10), text: 'x' }), 'the runner is stopping');
});

// --- The runner with the codex harness -----------------------------------------

/** `spawn`: an app-server other than fakeCodex's (memoryCodex's real client). */
function codexRunner({ answers, env = { PATH: '/bin' }, spawn = null } = {}) {
  const codex = fakeCodex(answers);
  const clock = fakeClock(Date.parse('2026-12-20T16:00:00.000Z'));
  const exits = [];
  const frames = [];
  const runner = createRunner({
    sessionId: SESSION_ID, runnerId: 'R1', versions: { bundle: 'b1', node: 'v22' },
    journal: createJournal({ path: null }),
    harnesses: {
      claude: async () => { throw new Error('no claude in this test'); },
      codex: async () => ({ startProblem: codexStartProblem, createBridge: (deps) => createCodexBridge({ ...deps, spawnAppServer: spawn || codex.spawn }) }),
    },
    spawnClaude: () => { throw new Error('no claude in this test'); },
    killGroup: () => true,
    now: clock.now, setTimer: clock.setTimeout, clearTimer: clock.clearTimeout,
    cleanupFiles: () => {}, closeServer: () => {}, exit: (code) => exits.push(code),
    env, pid: 4242,
    chromeDefault: () => false,
    loadHistory: () => { throw new Error('no transcript in this test'); },
  });
  const conn = {
    send(f) { frames.push(JSON.parse(JSON.stringify(f))); }, close() {},
  };
  const events = () => frames.filter((f) => f.type === 'event').map((f) => f.event);
  const result = (id) => frames.find((f) => f.type === 'result' && f.command_id === id);
  return { runner, codex, clock, exits, frames, conn, events, result };
}

/**
 * The tasks crowd holds a runner for, from its events: AgentRuntimeSupervisor's
 * rule (`task.updated` live while `running` and not `ambient`, all gone at
 * `session.ended`), which its idle reaper reads as `liveTasks`.
 */
function crowdLiveTasks(events) {
  const live = new Set();
  for (const e of events) {
    if (e.type === 'session.ended') live.clear();
    if (e.type !== 'task.updated') continue;
    if (e.payload.status === 'running' && e.payload.ambient !== true) live.add(e.payload.task_id);
    else live.delete(e.payload.task_id);
  }
  return Array.from(live);
}

async function command(r, cmd) {
  r.runner.handleFrame(r.conn, cmd);
  for (let i = 0; i < 200 && !r.result(cmd.command_id); i += 1) await tick();
  return r.result(cmd.command_id);
}

// Forty minutes before the runner's clock (codexRunner's 16:00).
const EARLIER_TURN = { id: 'H1', status: 'completed', startedAt: 1797780000, completedAt: 1797780002, durationMs: 2000, itemsView: 'full', items: [
  { type: 'userMessage', id: 'u1', clientId: null, content: [{ type: 'text', text: 'run the tests' }], startedAtMs: 1797780000000 },
  { type: 'commandExecution', id: 'c1', command: 'npm test', cwd: '/work/acme', status: 'completed', aggregatedOutput: 'ok\n', exitCode: 0, commandActions: [], startedAtMs: 1797780000500, completedAtMs: 1797780001000 },
  { type: 'agentMessage', id: 'm1', text: 'All pass.', startedAtMs: 1797780001500, completedAtMs: 1797780001800 },
] };
const RESUME_START = { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex', resume: THREAD, import_history: true } };

test('a codex start with import_history sends the thread\'s earlier turns first, then the session it resumes, then its result', async () => {
  const r = codexRunner({ answers: { 'thread/turns/list': () => ({ data: [EARLIER_TURN], nextCursor: null }) } });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  const start = await command(r, RESUME_START);
  assert.equal(start.ok, true, start.error);
  const events = r.events();
  assertValid(events);
  // The earlier turns are older than the load: an event stream's `at` never goes back.
  assert.deepEqual(events.map((e) => `${e.type} ${e.payload.kind || e.payload.status || ''}`.trim()), [
    'item.upserted user_message', 'turn.started completed', 'item.upserted tool_call',
    'item.upserted assistant_message', 'turn.completed completed', 'session.started',
  ]);
  assert.deepEqual(events.map((e) => e.runner_seq), [1, 2, 3, 4, 5, 6], 'numbered as the runner sends them');
  assert.ok(events.slice(0, 5).every((e) => e.type === 'item.upserted' || e.payload.imported === true));
  const times = events.map((e) => Date.parse(e.at));
  assert.deepEqual(times, [...times].sort((a, b) => a - b));
  const resultAt = r.frames.indexOf(start);
  const lastImported = r.frames.findLastIndex((f) => f.type === 'event');
  assert.ok(lastImported < resultAt, 'the earlier turns go out before the start answers');

  // The live turn comes after them.
  await command(r, { type: 'message', command_id: uuid(2), text: 'and now?' });
  await flush();
  assert.equal(r.codex.last.params('turn/start')[0].threadId, THREAD);
});

test('warm asks nothing of Codex: its start already loaded the thread', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  assert.equal((await command(r, { ...RESUME_START, options: { ...RESUME_START.options, import_history: false } })).ok, true);
  const before = [r.codex.last.sent.length, r.events().length];
  assert.equal((await command(r, { type: 'warm', command_id: 'w1' })).ok, true);
  await flush();
  assert.deepEqual([r.codex.last.sent.length, r.events().length], before);
});

test('a codex start whose earlier turns can\'t be read still resumes, and a notice says why they aren\'t shown', async () => {
  const r = codexRunner({ answers: { 'thread/turns/list': () => { throw Object.assign(new Error('thread not loaded: x'), { code: -32600 }); } } });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  const start = await command(r, RESUME_START);
  assert.equal(start.ok, true, start.error);
  assert.deepEqual(r.events().map((e) => e.type), ['session.started', 'notice'], 'the notice after what the load sent');
  const notice = r.events().find((e) => e.type === 'notice');
  assert.equal(notice.payload.level, 'warning');
  assert.equal(notice.payload.code, 'history_unavailable');
  assert.equal(notice.payload.text, 'The conversation\'s earlier turns couldn\'t be read from Codex, so they aren\'t shown here.');
  assert.match(notice.payload.data.error, /thread not loaded/);
  assertValid(r.events());

  // Without import_history, or without a resume, nothing is read.
  for (const options of [{ ...RESUME_START.options, import_history: false }, { ...RESUME_START.options, resume: undefined }]) {
    const quiet = codexRunner({ answers: { 'thread/turns/list': () => { throw new Error('not asked'); } } });
    quiet.runner.handleFrame(quiet.conn, { type: 'hello', protocol: 1, ack_through: 0 });
    await flush();
    const ok = await command(quiet, { ...RESUME_START, options });
    assert.equal(ok.ok, true, ok.error);
    assert.equal(quiet.codex.last.params('thread/turns/list').length, 0);
  }
});

/**
 * codex-app-server.mjs's real client over in-memory streams, for what only it
 * does: a request past its deadline retires the process, killing it. Codex's
 * side is `answer(method, params, reply)`: `reply(result)` or
 * `reply(undefined, error)`, at once, later or never. Defaults cover the
 * load. A spawned entry's `die()` ends the process as a crash would.
 */
function memoryCodex(answer, { maxMessageBytes } = {}) {
  const spawned = [];
  function spawn(opts) {
    const stdin = new PassThrough();
    const stdout = new PassThrough();
    const kills = [];
    const received = [];
    let resolveExited;
    const exited = new Promise((resolve) => { resolveExited = resolve; });
    const end = (status) => { if (!stdout.writableEnded) stdout.end(); resolveExited(status); };
    const write = (frame) => { if (!stdout.writableEnded) stdout.write(`${JSON.stringify(frame)}\n`); };
    let buffer = '';
    stdin.setEncoding('utf8');
    stdin.on('data', (chunk) => {
      buffer += chunk;
      const lines = buffer.split('\n');
      buffer = lines.pop();
      for (const line of lines) {
        if (!line) continue;
        const frame = JSON.parse(line);
        if (!frame.method || !('id' in frame)) continue;
        received.push(frame);
        const reply = (result, error) => write(error ? { id: frame.id, error } : { id: frame.id, result });
        const params = frame.params || {};
        switch (frame.method) {
          case 'initialize':
            reply({ userAgent: 'crow/0.171.0 (Mac OS 26.4.0; arm64) dumb (crow; 0.0.0)', codexHome: '/home/u/.codex', platformFamily: 'unix', platformOs: 'macos' });
            break;
          case 'config/read': reply({ config: {} }); break;
          case 'account/read': reply({ account: { type: 'chatgpt' }, requiresOpenaiAuth: true }); break;
          case 'thread/resume':
            reply({ thread: { id: params.threadId }, model: 'gpt-test', reasoningEffort: 'medium', cwd: params.cwd, modelProvider: 'openai' });
            break;
          case 'turn/start': reply({ turn: { id: 'T1', status: 'inProgress', items: [] } }); break;
          default:
            if (!answer(frame.method, params, reply)) reply(undefined, { code: -32601, message: `no answer for ${frame.method}` });
        }
      }
    });
    stdin.on('end', () => end({ code: 0, signal: null }));
    const client = createCodexAppServerClient({
      stdin, stdout, exited, clock: opts.clock, log: () => {}, ...(maxMessageBytes ? { maxMessageBytes } : {}),
      kill: (signal) => { kills.push(signal); end({ code: null, signal }); },
    });
    spawned.push({ client, kills, received, die: () => end({ code: 1, signal: null }) });
    return client;
  }
  return { spawn, spawned, get last() { return spawned.at(-1); } };
}

const sentOf = (codex, method) => codex.spawned.flatMap((s) => s.received).filter((f) => f.method === method);

async function untilSent(codex, method, n = 1) {
  for (let i = 0; i < 400 && sentOf(codex, method).length < n; i += 1) await tick();
  assert.equal(sentOf(codex, method).length, n, `${method} was sent`);
}

test('earlier turns Codex doesn\'t list in time leave a notice: the read never retires Codex, and the session goes on', async () => {
  // The real client retires a process whose request outlives its deadline
  // (codex-app-server.mjs). The history read gives up on its own instead.
  let late = null;
  const codex = memoryCodex((method, _params, reply) => {
    if (method !== 'thread/turns/list') return false;
    late = reply; // Codex answers long after the read gave up.
    return true;
  });
  const r = codexRunner({ spawn: codex.spawn });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  r.runner.handleFrame(r.conn, RESUME_START);
  await untilSent(codex, 'thread/turns/list');
  r.clock.advance(HISTORY_READ_TIMEOUT_MS + 1);
  for (let i = 0; i < 400 && !r.result('s1'); i += 1) await tick();
  const start = r.result('s1');
  assert.ok(start, 'the start answers');
  assert.equal(start.ok, true, start.error);
  assert.deepEqual(r.events().map((e) => e.type), ['session.started', 'notice']);
  const notice = r.events().at(-1);
  assert.equal(notice.payload.code, 'history_unavailable');
  assert.match(notice.payload.data.error, /didn't list the thread's turns in 4 s/);
  assert.deepEqual(codex.last.kills, [], 'Codex lives on');
  assert.equal(codex.last.client.terminationError, null);
  assert.equal(r.exits.length, 0);

  // Its answer, when it comes, is dropped, and the session takes its turn on the same Codex.
  late({ data: [EARLIER_TURN], nextCursor: null });
  await flush();
  await command(r, { type: 'message', command_id: uuid(2), text: 'and now?' });
  await untilSent(codex, 'turn/start');
  assert.equal(codex.spawned.length, 1);
  assert.equal(r.events().some((e) => e.payload && e.payload.imported), false);
  assert.equal(r.events().some((e) => e.type === 'session.ended'), false);
  assertValid(r.events());
});

test('a page over the client\'s message cap leaves a notice: Codex lives on, and the session goes on (crow#1874 review)', async () => {
  // Inline images can make one page of full items larger than the cap the
  // client holds every line to; that ends the connection for any other answer.
  const big = { ...EARLIER_TURN, items: [{ type: 'agentMessage', id: 'm9', text: 'x'.repeat(8192) }] };
  const codex = memoryCodex((method, _params, reply) => {
    if (method !== 'thread/turns/list') return false;
    reply({ data: [big], nextCursor: null });
    return true;
  }, { maxMessageBytes: 4096 });
  const r = codexRunner({ spawn: codex.spawn });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  r.runner.handleFrame(r.conn, RESUME_START);
  for (let i = 0; i < 400 && !r.result('s1'); i += 1) await tick();
  const start = r.result('s1');
  assert.ok(start, 'the start answers');
  assert.equal(start.ok, true, start.error);
  assert.deepEqual(r.events().map((e) => e.type), ['session.started', 'notice']);
  const notice = r.events().at(-1);
  assert.equal(notice.payload.code, 'history_unavailable');
  assert.match(notice.payload.data.error, /exceeded 4096 bytes/);
  assert.deepEqual(codex.last.kills, [], 'Codex lives on');
  assert.equal(codex.last.client.terminationError, null);

  await command(r, { type: 'message', command_id: uuid(2), text: 'and now?' });
  await untilSent(codex, 'turn/start');
  assert.equal(codex.spawned.length, 1);
  assert.equal(r.events().some((e) => e.type === 'session.ended'), false);
  assertValid(r.events());
});

test('a later page Codex doesn\'t list in time keeps the newer turns, and Codex lives on', async () => {
  const codex = memoryCodex((method, params, reply) => {
    if (method !== 'thread/turns/list') return false;
    if (!params.cursor) reply({ data: [EARLIER_TURN], nextCursor: 'older' });
    return true; // the older page never comes
  });
  const r = codexRunner({ spawn: codex.spawn });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  r.runner.handleFrame(r.conn, RESUME_START);
  await untilSent(codex, 'thread/turns/list', 2);
  r.clock.advance(HISTORY_READ_TIMEOUT_MS + 1);
  for (let i = 0; i < 400 && !r.result('s1'); i += 1) await tick();
  const start = r.result('s1');
  assert.ok(start, 'the start answers');
  assert.equal(start.ok, true, start.error);
  const events = r.events();
  assertValid(events);
  assert.equal(events.at(-1).type, 'session.started');
  const partial = events.find((e) => e.type === 'notice' && e.payload.code === 'history_partial');
  assert.deepEqual(partial.payload.data, { turns_shown: 1 }, 'how many turns there are is unknown');
  assert.equal(events.filter((e) => e.type === 'turn.completed' && e.payload.imported).length, 1);
  assert.deepEqual(codex.last.kills, [], 'Codex lives on');
  assert.equal(codex.last.client.terminationError, null);
  assert.equal(events.some((e) => e.type === 'session.ended'), false);
});

/**
 * A start answers once the earlier turns are read. Codex dying, or the runner
 * stopping, by then fails it as a failed load does: crowd stops the runner,
 * and a switch rolls back to the terminal. What was read is dropped, so
 * nothing follows the session's end and the next start reads it again.
 */
async function startThatEndsDuringTheImport(pages, end) {
  const codex = memoryCodex((method, params, reply) => {
    if (method !== 'thread/turns/list') return false;
    const page = pages[params.cursor || 'first'];
    if (page) reply(page);
    return true; // the rest never come
  });
  const r = codexRunner({ spawn: codex.spawn });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  r.runner.handleFrame(r.conn, RESUME_START);
  await untilSent(codex, 'thread/turns/list', Object.keys(pages).length + 1);
  end(r, codex);
  for (let i = 0; i < 400 && !r.result('s1'); i += 1) await tick();
  const start = r.result('s1');
  assert.ok(start, 'the start answers');
  return { r, codex, start };
}

test('Codex dying while its earlier turns are read fails the start, which nothing imported follows', async () => {
  for (const pages of [{}, { first: { data: [EARLIER_TURN], nextCursor: 'older' } }]) {
    const { r, start } = await startThatEndsDuringTheImport(pages, (_r, codex) => codex.last.die());
    assert.equal(start.ok, false);
    assert.match(start.error, /^Codex didn't start: Codex app-server exited with code 1/);
    const events = r.events();
    assertValid(events);
    assert.equal(events.some((e) => e.payload && e.payload.imported), false, 'what was read is dropped');
    assert.equal(events.some((e) => e.type === 'notice' && /^history_/.test(e.payload.code)), false);
    assert.equal(events.some((e) => e.type === 'session.ended'), false, 'the start failed: the session didn\'t crash');
    assert.ok(events.some((e) => e.type === 'notice' && e.payload.code === 'codex_exited'));
    assert.deepEqual(r.exits, []);

    // crowd stops a runner whose start failed: the session ends last.
    await command(r, { type: 'shutdown', command_id: 'sd', reason: 'stopped' });
    for (let i = 0; i < 400 && !r.events().some((e) => e.type === 'session.ended'); i += 1) await tick();
    assert.equal(r.events().at(-1).type, 'session.ended');
    assert.equal(r.events().at(-1).payload.reason, 'stopped');
    assertValid(r.events());
  }
});

test('a runner stopped while the earlier turns are read fails the start, and its end comes last', async () => {
  for (const pages of [{}, { first: { data: [EARLIER_TURN], nextCursor: 'older' } }]) {
    const { r, codex, start } = await startThatEndsDuringTheImport(pages, (runner) => {
      runner.runner.handleFrame(runner.conn, { type: 'shutdown', command_id: 'sd', reason: 'stopped' });
    });
    assert.equal(start.ok, false);
    assert.equal(start.error, 'the runner is shutting down');
    for (let i = 0; i < 400 && !r.events().some((e) => e.type === 'session.ended'); i += 1) await tick();
    const events = r.events();
    assertValid(events);
    assert.deepEqual(events.map((e) => e.type), ['session.started', 'session.ended']);
    assert.deepEqual(codex.last.kills, [], 'closed, not killed');
  }
});

test('the runner starts codex: session.started names it, and set_options and options are Codex\'s', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  const start = await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex', effort: 'xhigh' } });
  assert.equal(start.ok, true, start.error);
  assert.equal(start.harness, 'codex');
  assert.equal(r.events().some((e) => e.type === 'session.started'), false, 'a new thread waits for its first turn');
  assert.equal(r.codex.last.opts.codexPath, '/opt/codex/bin/codex');

  const set = await command(r, { type: 'set_options', command_id: 's2', options: { permission_mode: 'auto', effort: 'low' } });
  assert.equal(set.ok, true, set.error);
  const bad = await command(r, { type: 'set_options', command_id: 's3', options: { effort: 'Turbo Mode' } });
  assert.equal(bad.ok, false);
  const options = await command(r, { type: 'options', command_id: 's4' });
  assert.equal(options.ok, true, options.error);
  assert.equal(options.permission_mode, 'auto');
  assert.equal(options.effort, 'low');

  await command(r, { type: 'message', command_id: uuid(1), text: 'go' });
  await flush();
  const turn = r.codex.last.params('turn/start')[0];
  assert.equal(turn.approvalsReviewer, 'auto_review');
  assert.equal(turn.effort, 'low');
  const started = r.events().find((e) => e.type === 'session.started');
  assert.equal(started.payload.harness, 'codex');
  assert.equal(started.payload.conversation_id, THREAD);
  assert.equal(r.runner.state.sdkSessionId, THREAD);
  assertValid(r.events());
});

test('a runner stopped before its first message leaves crowd no conversation to resume; once a turn ran, the next runner resumes it', async () => {
  const [FIRST, SECOND] = NEW_THREADS;
  const store = codexThreadStore(NEW_THREADS);
  const startOptions = { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' };
  const welcome = async (r) => {
    r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
    await flush();
    return r.frames.filter((f) => f.type === 'welcome').at(-1);
  };
  const stop = async (r) => {
    const done = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'stopped' });
    assert.equal(done.ok, true, done.error);
    r.clock.advance(10_000);
    await flush();
    assert.equal(r.events().at(-1).type, 'session.ended');
    assertValid(r.events());
  };
  // crowd's `start-agent` with no prompt: the runner loads a thread, and nothing runs in it.
  {
    const r = codexRunner({ answers: store });
    await welcome(r);
    const start = await command(r, { type: 'start', command_id: 's1', options: startOptions });
    assert.equal(start.ok, true, start.error);
    assert.equal((await welcome(r)).sdk_session_id, null);
    await stop(r);
    // crowd stores a conversation id from session.started or the welcome: neither names this one.
    assert.equal(r.events().some((e) => e.type === 'session.started'), false);
    assert.equal(store.rollouts.has(FIRST), false, 'Codex has nothing for it');
  }
  // So the next runner starts afresh, and its thread is the session's once a turn ran.
  {
    const r = codexRunner({ answers: store });
    await welcome(r);
    const start = await command(r, { type: 'start', command_id: 's1', options: startOptions });
    assert.equal(start.ok, true, start.error);
    await command(r, { type: 'message', command_id: uuid(1), text: 'go' });
    await flush();
    r.codex.last.notify('turn/started', { threadId: SECOND, turn: { id: 'T1', status: 'inProgress' } });
    r.codex.last.notify('turn/completed', { threadId: SECOND, turn: { id: 'T1', status: 'completed' } });
    await flush();
    assert.equal(r.events().find((e) => e.type === 'session.started').payload.conversation_id, SECOND);
    assert.equal((await welcome(r)).sdk_session_id, SECOND);
    await stop(r);
  }
  {
    const r = codexRunner({ answers: store });
    await welcome(r);
    const start = await command(r, { type: 'start', command_id: 's1', options: { ...startOptions, resume: SECOND } });
    assert.equal(start.ok, true, start.error);
    assert.deepEqual(r.codex.last.params('thread/resume').map((p) => p.threadId), [SECOND]);
    assert.equal(r.events().find((e) => e.type === 'session.started').payload.conversation_id, SECOND, 'a resumed thread is announced at once');
    await stop(r);
  }
});

test('a review start says it keeps the clone\'s config out; any other start says nothing of it (crow#1875)', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  const start = await command(r, { type: 'start', command_id: 's1', options: {
    cwd: '/dev/crow-reviews/acme-42', harness: 'codex', binary: '/opt/codex/bin/codex', permission_mode: 'auto', review_isolation: true,
  } });
  assert.equal(start.ok, true, start.error);
  assert.equal(start.review_isolation, true);
  assert.equal(r.codex.last.params('thread/start')[0].config.project_doc_max_bytes, 0);

  const plain = codexRunner();
  plain.runner.handleFrame(plain.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  const work = await command(plain, { type: 'start', command_id: 's1', options: {
    cwd: '/dev/.crow/managers/m', harness: 'codex', binary: '/opt/codex/bin/codex', writable_roots: ['/dev'],
    skills_plugin: '/dev/.claude/session-plugin',
  } });
  assert.equal(work.ok, true, work.error);
  assert.deepEqual(plain.codex.last.params('skills/extraRoots/set'), [{ extraRoots: ['/dev/.claude/session-plugin/skills'] }]);
  assert.equal('review_isolation' in work, false);
  await command(plain, { type: 'message', command_id: uuid(1), text: 'go' });
  await flush();
  assert.ok(plain.codex.last.params('turn/start')[0].sandboxPolicy.writableRoots.includes('/dev'));
});

test('the runner hands options.mcp_servers to the thread', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  const crow = { command: '/bin/crow-mcp', args: ['--stdio'], env: { CROW_SESSION_ID: SESSION_ID } };
  const start = await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex', mcp_servers: { crow } } });
  assert.equal(start.ok, true, start.error);
  assert.deepEqual(r.codex.last.params('thread/start')[0].config['mcp_servers.crow'], crow);
});

test('a codex start with the options crowd sends routes through the gateway and excludes its secrets', async () => {
  const r = codexRunner({ env: { PATH: '/bin', CROW_CORVEIL_GATEWAY_KEY: 'sk-citadel-TESTTESTTEST' } });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  // As AgentRuntimeEnvironment.codexStartOptions and the supervisor build it (crow#1872).
  const start = await command(r, { type: 'start', command_id: 's1', options: {
    harness: 'codex', binary: '/opt/codex/bin/codex', cwd: '/work/acme', permission_mode: 'default', effort: 'high',
    exclude_env: ['CROW_CORVEIL_GATEWAY_KEY'], gateway: CROWD_GATEWAY,
  } });
  assert.equal(start.ok, true, start.error);
  const c = r.codex.last;
  assert.deepEqual(c.methods(), ['initialize', 'config/read', 'account/read', 'thread/start']);
  const config = c.params('thread/start')[0].config;
  assert.deepEqual(config['shell_environment_policy.exclude'], ['CROW_CORVEIL_GATEWAY_KEY']);
  assert.equal(config.model_provider, 'crow-corveil');
  assert.deepEqual(config['model_providers.crow-corveil'].env_http_headers, CROWD_GATEWAY.env_http_headers);
  assert.deepEqual(config['model_providers.crow-corveil'].http_headers, { 'X-Corveil-Upstream': 'chatgpt_codex' });
  assert.equal(JSON.stringify(c.sent).includes('sk-citadel'), false, 'the key is never in what Crow sends Codex');
});

test('a codex start that can\'t load fails, naming why', async () => {
  const r = codexRunner({ answers: { 'thread/start': () => { throw new Error('model provider crow-corveil not found'); } } });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  const start = await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
  assert.equal(start.ok, false);
  assert.match(start.error, /^Codex didn't start: model provider crow-corveil not found/);
  const refused = await command(r, { type: 'start', command_id: 's2', options: { cwd: '/w', harness: 'codex', binary: '/c', gateway: { base_url: 'https://gw' } } });
  assert.match(refused.error, /gateway's key isn't in the runner's environment/);
});

test('the runner answers Codex\'s request from crowd\'s respond, names it pending in its welcome, and interrupts a turn still starting', async () => {
  let answer;
  const r = codexRunner({ answers: { 'turn/start': () => new Promise((resolve) => { answer = resolve; }) } });
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
  await command(r, { type: 'message', command_id: uuid(1), text: 'clean up' });
  await flush();
  // Codex hasn't named the turn yet: the interrupt waits for it rather than say idle.
  const early = await command(r, { type: 'interrupt', command_id: 'i1' });
  assert.equal(early.ok, true, early.error);
  assert.equal(early.idle, undefined);
  answer({ turn: { id: 'T1', status: 'inProgress', items: [] } });
  await flush();
  const c = r.codex.last;
  assert.deepEqual(c.params('turn/interrupt'), [{ threadId: THREAD, turnId: 'T1' }]);
  c.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  c.notify('item/started', { turnId: 'T1', item: { type: 'commandExecution', id: 'call_1', command: 'rm -rf build', cwd: '/work/acme', status: 'inProgress', commandActions: [] } });
  const asked = c.ask('item/commandExecution/requestApproval', { threadId: THREAD, turnId: 'T1', itemId: 'call_1', command: 'rm -rf build' });
  await flush();
  const requestId = codexIds.request(THREAD, 'call_1');
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  assert.deepEqual(r.frames.filter((f) => f.type === 'welcome').at(-1).pending_requests, [requestId]);
  const bad = await command(r, { type: 'respond', command_id: 'r0', request_id: requestId, decision: 'sure' });
  assert.equal(bad.ok, false);
  const ok = await command(r, { type: 'respond', command_id: 'r1', request_id: requestId, decision: 'cancel' });
  assert.equal(ok.ok, true, ok.error);
  assert.deepEqual(await asked, { decision: 'cancel' });
  const done = r.events().find((e) => e.type === 'request.resolved').payload;
  assert.equal(done.decision, 'cancel');
  c.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  await flush();
  assert.equal(r.runner.state.turnState, 'interrupted');
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  assert.deepEqual(r.frames.filter((f) => f.type === 'welcome').at(-1).pending_requests, []);
  assertValid(r.events());
});

test('a stop mid-turn ends the turn and its items interrupted, with their text, before session.ended', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
  await command(r, { type: 'message', command_id: uuid(1), text: 'run the tests' });
  await flush();
  const c = r.codex.last;
  c.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  c.notify('item/started', { turnId: 'T1', item: { type: 'commandExecution', id: 'call_test', command: 'npm test', cwd: '/work/acme', status: 'inProgress', commandActions: [] } });
  c.notify('item/started', { turnId: 'T1', item: { type: 'agentMessage', id: 'msg_1', text: '' } });
  c.notify('item/agentMessage/delta', { turnId: 'T1', itemId: 'msg_1', delta: 'Running the tests now.' });
  await command(r, { type: 'message', command_id: uuid(2), text: 'then push' });
  const stop = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'stopped', when: 'now' });
  assert.equal(stop.ok, true, stop.error);
  await flush();
  r.clock.advance(10_000);
  await flush();
  const events = r.events();
  const ended = events.findIndex((e) => e.type === 'session.ended');
  assert.ok(ended > 0, 'the session ended');
  assert.equal(ended, events.length - 1, 'nothing after session.ended');
  const before = events.slice(0, ended);
  assert.equal(before.find((e) => e.type === 'turn.completed').payload.status, 'interrupted');
  const last = (id) => before.filter((e) => e.payload.item_id === codexIds.item(THREAD, id)).at(-1).payload;
  assert.equal(last('call_test').status, 'interrupted');
  assert.equal(last('call_test').result.interrupted, true);
  assert.equal(last('msg_1').text, 'Running the tests now.');
  assert.equal(last(uuid(2)).status, 'cancelled');
  assert.equal(c.closed, true);
  assert.deepEqual(r.exits, [0]);
  assertValid(events);
});

test('shutdown {when: "idle"} waits for a subagent still at work after its turn', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
  await command(r, { type: 'message', command_id: uuid(1), text: 'have a helper count the TODOs' });
  await flush();
  const c = r.codex.last;
  const CHILD = '019f3b2a-0000-7000-8000-0000000000dd';
  c.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  c.notify('item/started', { turnId: 'T1', item: { type: 'subAgentActivity', id: 'call_spawn', kind: 'started', agentThreadId: CHILD, agentPath: '/root/todo_count' } });
  c.notify('turn/started', { threadId: CHILD, turn: { id: 'C1', status: 'inProgress' } });
  c.notify('item/started', { threadId: CHILD, turnId: 'C1', item: { type: 'commandExecution', id: 'call_grep', command: 'grep -rn TODO src/', cwd: '/work/acme', status: 'inProgress', commandActions: [] } });
  // The main turn ends; the subagent goes on.
  c.notify('turn/completed', { turn: { id: 'T1', status: 'completed' } });
  await flush();
  assert.equal(r.runner.state.turnState, 'idle');
  // crowd's reaper holds the runner too: the subagent is a live task.
  assert.deepEqual(crowdLiveTasks(r.events()), [codexIds.item(THREAD, 'call_spawn')]);
  const spawned = r.events().find((e) => e.type === 'task.updated').payload;
  assert.equal(spawned.kind, 'subagent');
  assert.equal(spawned.description, 'todo_count');
  assert.equal(spawned.item_id, codexIds.item(THREAD, 'call_spawn'));
  const stop = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' });
  assert.equal(stop.ok, true, stop.error);
  r.clock.advance(60_000);
  await flush();
  assert.equal(r.runner.state.closing, false, 'the subagent still works');
  assert.equal(c.closed, false);
  // It finishes: then the runner stops.
  c.notify('item/completed', { threadId: CHILD, turnId: 'C1', item: { type: 'commandExecution', id: 'call_grep', command: 'grep -rn TODO src/', cwd: '/work/acme', status: 'completed', aggregatedOutput: 'src/a.ts:1: // TODO\n', exitCode: 0, commandActions: [] } });
  c.notify('item/completed', { threadId: CHILD, turnId: 'C1', item: { type: 'agentMessage', id: 'msg_c', text: '1 TODO.' } });
  c.notify('turn/completed', { threadId: CHILD, turn: { id: 'C1', status: 'completed' } });
  await flush();
  // It stops once the moment for a turn that reads the end (the task wake) has passed.
  assert.equal(r.runner.state.closing, false);
  r.clock.advance(TASK_WAKE_MS);
  await flush();
  assert.equal(r.runner.state.closing, true);
  r.clock.advance(10_000);
  await flush();
  const events = r.events();
  const task = events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, 'call_spawn')).at(-1).payload;
  assert.equal(task.status, 'completed', 'it ended on its own, never interrupted');
  assert.equal(task.output_text, '1 TODO.');
  assert.equal(events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(CHILD, 'call_grep')).at(-1).payload.status, 'completed');
  const ended = events.filter((e) => e.type === 'task.updated').at(-1).payload;
  assert.equal(ended.status, 'completed');
  assert.equal(ended.summary, '1 TODO.');
  assert.deepEqual(crowdLiveTasks(events), []);
  assert.equal(events.at(-1).type, 'session.ended');
  assertValid(events);
});

test('a finished subagent a follow-up task wakes in a later turn shows working again, and an idle shutdown waits for it', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
  await command(r, { type: 'message', command_id: uuid(1), text: 'have a helper count the TODOs' });
  await flush();
  const c = r.codex.last;
  const CHILD = '019f3b2a-0000-7000-8000-0000000000ff';
  const fixCmd = (status) => ({ type: 'commandExecution', id: 'call_fix', command: 'sed -i s/TODO/DONE/ src/a.ts', cwd: '/work/acme', status, commandActions: [] });
  // Turn 1: the subagent runs, and finishes before the turn does.
  c.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  c.notify('item/started', { turnId: 'T1', item: { type: 'subAgentActivity', id: 'call_spawn', kind: 'started', agentThreadId: CHILD, agentPath: '/root/todo_count' } });
  c.notify('turn/started', { threadId: CHILD, turn: { id: 'C1', status: 'inProgress' } });
  c.notify('item/completed', { threadId: CHILD, turnId: 'C1', item: { type: 'agentMessage', id: 'msg_c1', text: '3 TODOs.' } });
  c.notify('turn/completed', { threadId: CHILD, turn: { id: 'C1', status: 'completed' } });
  c.notify('turn/completed', { turn: { id: 'T1', status: 'completed' } });
  await flush();
  // Turn 2: followup_task wakes it, and the main turn ends while it works.
  await command(r, { type: 'message', command_id: uuid(2), text: 'have it fix them' });
  await flush();
  const followup = { type: 'subAgentActivity', id: 'call_followup', kind: 'interacted', agentThreadId: CHILD, agentPath: '/root/todo_count' };
  c.notify('turn/started', { turn: { id: 'T2', status: 'inProgress' } });
  c.notify('item/started', { turnId: 'T2', item: followup });
  c.notify('item/completed', { turnId: 'T2', item: followup });
  c.notify('turn/started', { threadId: CHILD, turn: { id: 'C2', status: 'inProgress' } });
  c.notify('turn/completed', { turn: { id: 'T2', status: 'completed' } });
  c.notify('item/started', { threadId: CHILD, turnId: 'C2', item: fixCmd('inProgress') });
  await flush();
  const taskId = codexIds.item(THREAD, 'call_spawn');
  const task = () => r.events().filter((e) => e.type === 'item.upserted' && e.payload.item_id === taskId).map((e) => e.payload);
  assert.equal(task().at(-1).status, 'running', 'at work again');
  assert.equal(task().at(-1).output_text, undefined, 'its first result is history');
  const known = new Set(r.events().filter((e) => e.type === 'turn.started').map((e) => e.payload.turn_id));
  const fix = () => r.events().filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(CHILD, 'call_fix')).at(-1).payload;
  assert.ok(known.has(fix().turn_id), `${fix().turn_id} is a turn the timeline knows`);
  assert.equal(fix().parent_item_id, taskId);
  assert.equal(r.runner.state.turnState, 'idle');
  // Its first run never outlived turn 1; woken past turn 2, it is a task, which crowd holds the runner for.
  assert.deepEqual(crowdLiveTasks(r.events()), [taskId]);
  const stop = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' });
  assert.equal(stop.ok, true, stop.error);
  r.clock.advance(60_000);
  await flush();
  assert.equal(r.runner.state.closing, false, 'the subagent still works');
  assert.equal(c.closed, false);
  c.notify('item/completed', { threadId: CHILD, turnId: 'C2', item: { ...fixCmd('completed'), aggregatedOutput: '', exitCode: 0 } });
  c.notify('item/completed', { threadId: CHILD, turnId: 'C2', item: { type: 'agentMessage', id: 'msg_c2', text: 'Fixed all 3.' } });
  c.notify('turn/completed', { threadId: CHILD, turn: { id: 'C2', status: 'completed' } });
  await flush();
  // It stops once the moment for a turn that reads the end (the task wake) has passed.
  assert.equal(r.runner.state.closing, false);
  r.clock.advance(TASK_WAKE_MS);
  await flush();
  assert.equal(r.runner.state.closing, true);
  r.clock.advance(10_000);
  await flush();
  const statuses = task().map((p) => p.status).filter((s, i, all) => s !== all[i - 1]);
  assert.deepEqual(statuses, ['running', 'completed', 'running', 'completed']);
  assert.equal(task().at(-1).output_text, 'Fixed all 3.');
  assert.equal(fix().status, 'completed', 'never interrupted');
  assert.deepEqual(crowdLiveTasks(r.events()), []);
  const events = r.events();
  assert.equal(events.at(-1).type, 'session.ended');
  assertValid(events);
});

test('a subagent\'s own subagent outlives both their turns: shown working, and an idle shutdown waits for it', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
  await command(r, { type: 'message', command_id: uuid(1), text: 'have a helper audit the deps' });
  await flush();
  const c = r.codex.last;
  const A = '019f3b2a-0000-7000-8000-0000000000a1';
  const B = '019f3b2a-0000-7000-8000-0000000000b2';
  const audit = (status, extra = {}) => ({ type: 'commandExecution', id: 'call_audit', command: "/bin/zsh -lc 'npm audit'", cwd: '/work/acme', status, commandActions: [], ...extra });
  c.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  c.notify('item/started', { turnId: 'T1', item: { type: 'subAgentActivity', id: 'call_a', kind: 'started', agentThreadId: A, agentPath: '/root/auditor' } });
  c.notify('turn/started', { threadId: A, turn: { id: 'A1', status: 'inProgress' } });
  // A launches B, and A's turn ends while B works.
  c.notify('item/started', { threadId: A, turnId: 'A1', item: { type: 'subAgentActivity', id: 'call_b', kind: 'started', agentThreadId: B, agentPath: '/root/auditor/npm' } });
  c.notify('turn/started', { threadId: B, turn: { id: 'B1', status: 'inProgress' } });
  c.notify('item/completed', { threadId: A, turnId: 'A1', item: { type: 'agentMessage', id: 'msg_a', text: 'B is on it.' } });
  c.notify('turn/completed', { threadId: A, turn: { id: 'A1', status: 'completed' } });
  c.notify('turn/completed', { turn: { id: 'T1', status: 'completed' } });
  c.notify('item/started', { threadId: B, turnId: 'B1', item: audit('inProgress') });
  await flush();
  const last = (id) => r.events().filter((e) => e.type === 'item.upserted' && e.payload.item_id === id).at(-1).payload;
  const taskB = codexIds.item(A, 'call_b');
  assert.equal(last(codexIds.item(THREAD, 'call_a')).status, 'completed', 'A ended');
  assert.equal(last(taskB).status, 'running', 'B still works');
  assert.equal(last(taskB).parent_item_id, codexIds.item(THREAD, 'call_a'));
  // A ended inside the main turn; B outlived A's turn, and is the live task crowd holds the runner for.
  assert.deepEqual(crowdLiveTasks(r.events()), [taskB]);
  const stop = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' });
  assert.equal(stop.ok, true, stop.error);
  r.clock.advance(60_000);
  await flush();
  assert.equal(r.runner.state.closing, false, 'B still works');
  assert.equal(c.closed, false);
  c.notify('item/completed', { threadId: B, turnId: 'B1', item: audit('completed', { aggregatedOutput: '0 vulnerabilities\n', exitCode: 0 }) });
  c.notify('item/completed', { threadId: B, turnId: 'B1', item: { type: 'agentMessage', id: 'msg_b', text: 'No vulnerabilities.' } });
  c.notify('turn/completed', { threadId: B, turn: { id: 'B1', status: 'completed' } });
  await flush();
  // It stops once the moment for a turn that reads the end (the task wake) has passed.
  assert.equal(r.runner.state.closing, false);
  r.clock.advance(TASK_WAKE_MS);
  await flush();
  assert.equal(r.runner.state.closing, true);
  r.clock.advance(10_000);
  await flush();
  assert.equal(last(taskB).status, 'completed');
  assert.equal(last(taskB).output_text, 'No vulnerabilities.');
  assert.equal(last(codexIds.item(B, 'call_audit')).status, 'completed', 'never interrupted');
  assert.deepEqual(crowdLiveTasks(r.events()), []);
  const events = r.events();
  assert.equal(events.at(-1).type, 'session.ended');
  assertValid(events);
});

test('shutdown {when: "idle"} waits for a command still running after its turn, and a stop ends it interrupted', async () => {
  for (const end of ['exits', 'stop']) {
    const r = codexRunner();
    r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
    await flush();
    await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
    await command(r, { type: 'message', command_id: uuid(1), text: 'start the dev server' });
    await flush();
    const c = r.codex.last;
    const dev = (status, extra = {}) => ({ turnId: 'T1', item: { type: 'commandExecution', id: 'call_dev', command: "/bin/zsh -lc 'npm run dev'", cwd: '/work/acme', status, commandActions: [], ...extra } });
    c.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
    c.notify('item/started', dev('inProgress'));
    c.notify('turn/completed', { turn: { id: 'T1', status: 'completed' } });
    await flush();
    const row = () => r.events().filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, 'call_dev')).at(-1).payload;
    assert.equal(row().status, 'running', end);
    assert.equal(r.runner.state.turnState, 'idle');
    // crowd holds the runner for it, from its events and from the welcome a reconnect gets.
    assert.deepEqual(crowdLiveTasks(r.events()), [codexIds.item(THREAD, 'call_dev')]);
    r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
    await flush();
    assert.deepEqual(r.frames.filter((f) => f.type === 'welcome').at(-1).live_tasks, [codexIds.item(THREAD, 'call_dev')]);
    // Crow can't stop it on its own yet (crow#1871), and says so.
    const one = await command(r, { type: 'stop_task', command_id: `st-${end}`, task_id: codexIds.item(THREAD, 'call_dev') });
    assert.deepEqual([one.ok, one.stopped, one.reason], [true, false, 'unsupported']);
    const all = await command(r, { type: 'stop_task', command_id: `sa-${end}`, all: true });
    assert.deepEqual(all.tasks, [{ task_id: codexIds.item(THREAD, 'call_dev'), stopped: false, reason: 'unsupported' }]);
    if (end === 'exits') {
      const stop = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' });
      assert.equal(stop.ok, true, stop.error);
      r.clock.advance(60_000);
      await flush();
      assert.equal(r.runner.state.closing, false, 'the command still runs');
      c.notify('item/completed', dev('completed', { aggregatedOutput: 'stopped\n', exitCode: 0 }));
      await flush();
      r.clock.advance(TASK_WAKE_MS);
      await flush();
      assert.equal(r.runner.state.closing, true);
      assert.equal(row().status, 'completed');
      assert.deepEqual(crowdLiveTasks(r.events()), []);
    } else {
      const stop = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'stopped' });
      assert.equal(stop.ok, true, stop.error);
      await flush();
      assert.equal(row().status, 'interrupted', 'a stop says it cut the command off');
      assert.equal(row().result.interrupted, true);
      assert.equal(r.events().filter((e) => e.type === 'task.updated').at(-1).payload.status, 'interrupted');
    }
    r.clock.advance(10_000);
    await flush();
    const events = r.events();
    assert.equal(events.at(-1).type, 'session.ended', end);
    assertValid(events);
  }
});

test('a turn that fails or is interrupted leaves its command and its subagent running: shown working, and an idle shutdown waits for both', async () => {
  // Codex keeps both past the turn's end: unified exec's processes
  // (unified_exec_interrupt_preserves_long_running_session) and a subagent's thread.
  for (const end of ['failed', 'interrupted']) {
    const r = codexRunner();
    r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
    await flush();
    await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
    await command(r, { type: 'message', command_id: uuid(1), text: 'start the dev server, and have a helper run the tests' });
    await flush();
    const c = r.codex.last;
    const CHILD = '019f3b2a-0000-7000-8000-0000000000ab';
    const dev = (status, extra = {}) => ({ turnId: 'T1', item: { type: 'commandExecution', id: 'call_dev', command: "/bin/zsh -lc 'npm run dev'", cwd: '/work/acme', status, commandActions: [], ...extra } });
    const npmTest = (status, extra = {}) => ({ threadId: CHILD, turnId: 'C1', item: { type: 'commandExecution', id: 'call_test', command: 'npm test', cwd: '/work/acme', status, commandActions: [], ...extra } });
    c.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
    c.notify('item/started', dev('inProgress'));
    c.notify('item/started', { turnId: 'T1', item: { type: 'subAgentActivity', id: 'call_spawn', kind: 'started', agentThreadId: CHILD, agentPath: '/root/tester' } });
    c.notify('turn/started', { threadId: CHILD, turn: { id: 'C1', status: 'inProgress' } });
    if (end === 'interrupted') {
      const stop = await command(r, { type: 'interrupt', command_id: 'i1' });
      assert.equal(stop.ok, true, stop.error);
      assert.ok(c.sent.some(([m]) => m === 'turn/interrupt'));
      c.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
    } else {
      c.notify('turn/completed', { turn: { id: 'T1', status: 'failed', error: { message: 'The server is overloaded.', codexErrorInfo: 'serverOverloaded' } } });
    }
    await flush();
    assert.equal(r.events().filter((e) => e.type === 'turn.completed').at(-1).payload.status, end === 'failed' ? 'failed' : 'interrupted');
    // The subagent goes on: it starts a command after the main turn ended.
    c.notify('item/started', npmTest('inProgress'));
    await flush();
    const last = (id) => r.events().filter((e) => e.type === 'item.upserted' && e.payload.item_id === id).at(-1).payload;
    const devId = codexIds.item(THREAD, 'call_dev');
    const spawnId = codexIds.item(THREAD, 'call_spawn');
    assert.equal(last(devId).status, 'running', `${end}: the dev server`);
    assert.equal(last(spawnId).status, 'running', `${end}: the subagent`);
    assert.equal(last(codexIds.item(CHILD, 'call_test')).turn_id, codexIds.turn('T1'));
    // crowd holds the runner for both.
    assert.deepEqual(crowdLiveTasks(r.events()).sort(), [devId, spawnId].sort(), end);
    const stop = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' });
    assert.equal(stop.ok, true, stop.error);
    r.clock.advance(60_000);
    await flush();
    assert.equal(r.runner.state.closing, false, `${end}: both still run`);
    assert.equal(c.closed, false);
    // The subagent finishes; the dev server still runs.
    c.notify('item/completed', npmTest('completed', { aggregatedOutput: 'ok\n', exitCode: 0 }));
    c.notify('item/completed', { threadId: CHILD, turnId: 'C1', item: { type: 'agentMessage', id: 'msg_c', text: 'Tests pass.' } });
    c.notify('turn/completed', { threadId: CHILD, turn: { id: 'C1', status: 'completed' } });
    await flush();
    r.clock.advance(TASK_WAKE_MS + 60_000);
    await flush();
    assert.equal(last(spawnId).status, 'completed');
    assert.deepEqual(crowdLiveTasks(r.events()), [devId]);
    assert.equal(r.runner.state.closing, false, `${end}: the dev server still runs`);
    // Its process exits: then the runner stops.
    c.notify('item/completed', dev('completed', { aggregatedOutput: 'bye\n', exitCode: 0 }));
    await flush();
    r.clock.advance(TASK_WAKE_MS);
    await flush();
    assert.equal(r.runner.state.closing, true, end);
    assert.equal(last(devId).status, 'completed');
    assert.deepEqual(crowdLiveTasks(r.events()), []);
    r.clock.advance(10_000);
    await flush();
    const events = r.events();
    assert.equal(events.at(-1).type, 'session.ended', end);
    assertValid(events);
  }
});

test('Stop while Codex\'s reviewer looks at a command leaves nothing running: an idle shutdown goes ahead', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex', permission_mode: 'auto' } });
  await command(r, { type: 'message', command_id: uuid(1), text: 'touch a file outside the workspace' });
  await flush();
  const c = r.codex.last;
  const item = { type: 'commandExecution', id: 'call_touch', command: 'touch /tmp/outside', cwd: '/work/acme', processId: null, status: 'inProgress', commandActions: [] };
  const review = (status) => ({
    turnId: 'T1', reviewId: 'rev-1', targetItemId: 'call_touch', startedAtMs: 1_766_000_000_000, completedAtMs: 1_766_000_001_000,
    decisionSource: 'agent', review: { status, riskLevel: null, userAuthorization: null, rationale: null },
    action: { type: 'command', command: 'touch /tmp/outside', cwd: '/work/acme', source: 'shell' },
  });
  c.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  c.notify('item/started', { turnId: 'T1', item });
  c.notify('item/autoApprovalReview/started', review('inProgress'));
  const stop = await command(r, { type: 'interrupt', command_id: 'i1' });
  assert.equal(stop.ok, true, stop.error);
  c.notify('turn/completed', { turn: { id: 'T1', status: 'interrupted' } });
  c.notify('item/autoApprovalReview/completed', review('aborted'));
  await flush();
  assert.deepEqual(crowdLiveTasks(r.events()), []);
  assert.equal(r.events().filter((e) => e.type === 'item.upserted' && e.payload.item_id === codexIds.item(THREAD, 'call_touch')).at(-1).payload.status, 'cancelled');
  const idle = await command(r, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' });
  assert.equal(idle.ok, true, idle.error);
  r.clock.advance(1_000);
  await flush();
  assert.equal(r.runner.state.closing, true, 'nothing holds the runner');
  r.clock.advance(10_000);
  await flush();
  assert.equal(r.events().at(-1).type, 'session.ended');
  assertValid(r.events());
});

test('when Codex dies on its own the runner ends the session as crashed and exits non-zero', async () => {
  const r = codexRunner();
  r.runner.handleFrame(r.conn, { type: 'hello', protocol: 1, ack_through: 0 });
  await flush();
  await command(r, { type: 'start', command_id: 's1', options: { cwd: '/work/acme', harness: 'codex', binary: '/opt/codex/bin/codex' } });
  await command(r, { type: 'message', command_id: uuid(1), text: 'go' });
  await flush();
  r.codex.last.notify('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  r.codex.last.die('Codex app-server exited with signal SIGSEGV');
  await flush();
  r.clock.advance(10_000);
  await flush();
  const events = r.events();
  assert.equal(events.find((e) => e.type === 'turn.completed').payload.status, 'failed');
  const ended = events.find((e) => e.type === 'session.ended');
  assert.equal(ended.payload.reason, 'crashed');
  assert.deepEqual(r.exits, [1]);
  assertValid(events);
});

test('a form field\'s default is the answer that sends it, filled in only when it sends the same value (crow#1873 review)', () => {
  const schema = {
    type: 'object',
    properties: {
      team: { type: 'string', enum: ['platform', 'web'], enumNames: ['Platform', 'Web'], default: 'web' },
      name: { type: 'string', default: 'Sidebar bug' },
      count: { type: 'integer', default: 2 },
      urgent: { type: 'boolean', default: true },
      labels: { type: 'array', items: { enum: ['bug', 'chore'] }, default: ['chore', 'bug'] },
      meta: { type: 'string', default: { a: 1 } },
      stale: { type: 'string', enum: ['a', 'b'], default: 'c' },
      none: { type: 'string' },
    },
  };
  const byId = Object.fromEntries(formQuestions(schema).map((q) => [q.id, q.default]));
  assert.deepEqual(byId, {
    team: ['Web'], name: ['Sidebar bug'], count: ['2'], urgent: ['Yes'], labels: ['chore', 'bug'],
    meta: undefined, stale: undefined, none: undefined,
  });
  // Sending the filled-in defaults is sending the defaults.
  const filled = Object.fromEntries(Object.entries(byId).filter(([, d]) => d));
  assert.deepEqual(formContent(schema, filled).content, formContent(schema, {}).content);
  // A field emptied on purpose gets no default: a check-box field is sent as
  // [], any other is left out (crow#1873 review).
  const emptied = formContent(schema, { labels: [], name: '', urgent: [] });
  assert.deepEqual(emptied.content, { team: 'web', count: 2, labels: [], meta: { a: 1 }, stale: 'c' }, 'a field not named still gets its default');
  assert.deepEqual(emptied.contract.labels, []);
  assert.equal('name' in emptied.contract, false);
  // One the form needs can't be emptied.
  assert.deepEqual(formContent({ ...schema, required: ['name'] }, { name: '  ' }), { error: 'answer name: the form needs it' });
  assert.equal(formContent({ ...schema, required: ['labels'] }, { labels: [] }).error, undefined, 'an empty list is still a list');
  // A default no typed answer carries as it is ("" and "  - " are trimmed
  // away, crow#1873 review): its question still names it, and with the field
  // left out of the answers, as the card leaves a field that holds its
  // default, it goes out exactly, a required "" too.
  const blank = { type: 'object', required: ['note'], properties: {
    note: { type: 'string', default: '' }, pad: { type: 'string', default: '  - ' }, body: { type: 'string', default: 'a\nb' } } };
  assert.deepEqual(formQuestions(blank).map((q) => [q.id, q.default]), [['note', ['']], ['pad', ['  - ']], ['body', ['a\nb']]]);
  assert.deepEqual(formContent(blank, {}).content, { note: '', pad: '  - ', body: 'a\nb' });
  // An answer arrives trimmed, so a choice whose label has spaces at its ends
  // is still matched; a list of free text takes each value.
  const spaced = { type: 'object', properties: { team: { type: 'string', enum: ['Web ', 'Ops'] },
    tags: { type: 'array', items: { type: 'string' }, default: ['a', 'b'] } } };
  assert.deepEqual(formQuestions(spaced).map((q) => [q.id, q.default]), [['team', undefined], ['tags', ['a', 'b']]]);
  assert.deepEqual(formContent(spaced, { team: 'Web', tags: ['a', 'b', 'c'] }).content, { team: 'Web ', tags: ['a', 'b', 'c'] });
  assert.deepEqual(formContent(spaced, { team: ' Ops ' }).content, { team: 'Ops', tags: ['a', 'b'] });
  // Two choices with one title read their values too, so the card tells
  // them apart and an answer names the one picked (crow#1873 review).
  const twins = { type: 'object', properties: { p: { type: 'string', oneOf: [
    { const: 'id1', title: 'Web' }, { const: 'id2', title: 'Web' }, { const: 'id3', title: 'Ops' }], default: 'id2' } } };
  assert.deepEqual(formQuestions(twins)[0].options.map((o) => o.label), ['Web (id1)', 'Web (id2)', 'Ops']);
  assert.deepEqual(formQuestions(twins)[0].default, ['Web (id2)']);
  assert.deepEqual(formContent(twins, { p: 'Web (id1)' }).content, { p: 'id1' });
  assert.deepEqual(formContent(twins, { p: 'id1' }).content, { p: 'id1' }, 'a value names its choice too');
  assert.deepEqual(formContent(twins, {}).content, { p: 'id2' });
  assert.deepEqual(formContent(twins, { p: 'Web' }), { error: 'p: pick one of Web (id1), Web (id2), Ops' });
  // Two that still read the same get their place.
  const same = { type: 'object', properties: { q: { type: 'array', items: { enum: [1, '1'] } } } };
  assert.deepEqual(formQuestions(same)[0].options.map((o) => o.label), ['1 (1) #1', '1 (1) #2']);
  assert.deepEqual(formContent(same, { q: ['1 (1) #2'] }).content, { q: ['1'] });
  // A field named `constructor` is the form's own: its default, and the
  // check that a required one is answered.
  const ctor = { type: 'object', required: ['constructor'], properties: { constructor: { type: 'string', default: 'x' } } };
  assert.deepEqual(formContent(ctor, {}).content, { constructor: 'x' });
  assert.deepEqual(formContent({ ...ctor, properties: { constructor: { type: 'string' } } }, {}),
    { error: 'answer constructor: the form needs it' });
  // Only its own key answers a field: a description or title that reads as
  // another field's key doesn't take that field's answer (crow#1873 review).
  const named = { type: 'object', required: ['owner'], properties: {
    repo: { type: 'string', description: 'project', default: 'crow' }, project: { type: 'string' },
    owner: { type: 'string', title: 'team' }, team: { type: 'string' } } };
  assert.deepEqual(formContent(named, { project: ['Apollo'], team: ['Web'] }), { error: 'answer owner: the form needs it' });
  assert.deepEqual(formContent(named, { project: ['Apollo'], team: ['Web'], owner: ['me'] }).content,
    { repo: 'crow', project: 'Apollo', owner: 'me', team: 'Web' });
  // A free-text list's default with a line break isn't put in its box,
  // which takes one value a line: the reason names it, and left out it goes
  // as given.
  const broken = { type: 'object', properties: { tags: { type: 'array', items: { type: 'string' }, default: ['a\nb', 'c'] } } };
  assert.equal(formQuestions(broken)[0].default, undefined);
  assert.deepEqual(formContent(broken, {}).content, { tags: ['a\nb', 'c'] });
  const said = describeCodexRequest('mcpServer/elicitation/request', { threadId: 't', turnId: 'T1', serverName: 'linear', mode: 'form',
    message: 'Tag it.', requestedSchema: broken });
  assert.equal(said.reason, 'Tag it.\nA field you leave unanswered gets its default: tags = ["a\\nb","c"].');
  // A number with titled choices is picked by its title, as the card draws
  // it, or by its value; a free number is still read as one (crow#1873 review).
  const level = { type: 'object', properties: {
    p: { type: 'integer', oneOf: [{ const: 1, title: 'Low' }, { const: 2, title: 'High' }], default: 2 },
    n: { type: 'integer' } } };
  assert.deepEqual(formQuestions(level).map((q) => [q.id, q.options.map((o) => o.label), q.default]),
    [['p', ['Low', 'High'], ['High']], ['n', [], undefined]]);
  assert.deepEqual(formContent(level, { p: 'Low', n: '3' }).content, { p: 1, n: 3 });
  assert.deepEqual(formContent(level, { p: '2' }).content, { p: 2 });
  assert.deepEqual(formContent(level, { p: 'Medium' }), { error: 'p: pick one of Low, High' });
  assert.deepEqual(formContent(level, { n: 'x' }), { error: 'n: "x" isn\'t an integer' });
  // A padded label is matched before a value it reads as: the choice picked
  // is the one sent.
  const padded = { type: 'object', properties: { p: { oneOf: [{ const: 1, title: ' x ' }, { const: 'x', title: 'Y' }] } } };
  assert.deepEqual(formContent(padded, { p: ' x ' }).content, { p: 1 });
  assert.deepEqual(formContent(padded, { p: 'Y' }).content, { p: 'x' });
  // A choice that would read blank reads "(blank)", so it can be drawn and
  // picked, and sends its own value; a blank title falls back to the value
  // (crow#1873 review).
  const blanks = { type: 'object', required: ['p'], properties: {
    p: { type: 'string', enum: ['', 'a'], default: '' },
    q: { oneOf: [{ const: ' ', title: '' }, { const: 'b', title: '  ' }] },
    r: { type: 'array', items: { enum: ['', 'c'] } } } };
  assert.deepEqual(formQuestions(blanks).map((q) => [q.id, q.options.map((o) => o.label), q.default]),
    [['p', ['(blank)', 'a'], ['(blank)']], ['q', ['(blank)', 'b'], undefined], ['r', ['(blank)', 'c'], undefined]]);
  assert.deepEqual(formContent(blanks, {}).content, { p: '' });
  assert.deepEqual(formContent(blanks, { p: 'a' }).content, { p: 'a' });
  assert.deepEqual(formContent(blanks, { p: '(blank)', q: '(blank)', r: ['(blank)', 'c'] }),
    { content: { p: '', q: ' ', r: ['', 'c'] }, contract: { p: ['(blank)'], q: ['(blank)'], r: ['(blank)', 'c'] } });
});
