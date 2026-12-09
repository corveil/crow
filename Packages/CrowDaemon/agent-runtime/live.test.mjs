// node --test — one real turn on the canonical path (crow#1617).
//
// The replay test always runs: it plays fixtures/sdk/live-turn.ndjson, the SDK
// messages of one recorded live turn, through the canonical bridge. The live
// test is opt-in because it calls the model: one turn with about a dozen tool
// calls and a subagent, about a dollar on Opus.
//
//   CROW_LIVE_AGENT_SDK=1 npm test
//
//   CROW_LIVE_CLAUDE  the claude binary (default: the first `claude` on PATH)
//   CROW_LIVE_CWD     the folder the turn runs in (default: a fresh temp folder).
//                     Point it at a checkout when Claude Code signs in through
//                     that checkout's local settings. The turn only works on
//                     its own temp folder: a request for anything else is declined.
//   CROW_LIVE_RECORD  write the turn's SDK messages to this path, cleaned of
//                     the host by cleanRecording (fixtures/harness.mjs). That
//                     is how fixtures/sdk/live-turn.ndjson was made. Read the
//                     result before committing it.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createCanonicalBridge, sidecarOptions } from './bridge.mjs';
import { RECORDED_DIR, cleanRecording, playFixture, readSdkFixture, schemaErrors, withoutTimes } from './fixtures/harness.mjs';

const LIVE = process.env.CROW_LIVE_AGENT_SDK === '1';

/** What one turn must show, live or replayed. */
function checkTurn(events, dir) {
  for (const e of events) {
    const errors = schemaErrors(e);
    assert.equal(errors, null, `${e.type} fails schema.json: ${JSON.stringify(errors)}\n${JSON.stringify(e)}`);
  }
  const latest = new Map();
  for (const e of events) if (e.type === 'item.upserted') latest.set(e.payload.item_id, e.payload);
  const items = Array.from(latest.values());
  const tools = items.filter((p) => p.kind === 'tool_call');
  const file = `${dir}/notes.txt`;

  const [done] = events.filter((e) => e.type === 'turn.completed').map((e) => e.payload);
  assert.equal(done.status, 'completed', JSON.stringify(done.failure));
  assert.ok(done.usage.output_tokens > 0);

  // The edit, with its full old and new text.
  const edit = tools.find((p) => p.tool_kind === 'file_change' && p.input && p.input.file_path === file);
  assert.ok(edit, 'an edit of notes.txt');
  assert.equal(edit.status, 'completed');
  assert.match(edit.input.old_string, /color = blue/);
  assert.match(edit.input.new_string, /color = green/);
  assert.equal(edit.input_truncated, undefined);

  // The command and what it printed.
  const bash = tools.find((p) => p.tool_kind === 'command' && /cat\b/.test(p.input.command) && p.input.command.includes('notes.txt'));
  assert.ok(bash, 'a Bash call that prints notes.txt');
  assert.equal(bash.status, 'completed');
  assert.match(bash.output_text, /color = green/);

  // The todo list, steps and all.
  const lists = items.filter((p) => p.kind === 'todo_list');
  assert.ok(lists.length >= 1, 'a todo list');
  const steps = lists.at(-1).todos;
  assert.ok(steps.length >= 3, JSON.stringify(steps));
  assert.ok(steps.some((t) => t.status === 'completed'), JSON.stringify(steps));

  // The subagent: its task row, and the work it did inside its thread.
  const task = tools.find((p) => p.tool_kind === 'task');
  assert.ok(task, 'a subagent');
  assert.equal(task.status, 'completed');
  const children = items.filter((p) => p.parent_item_id === task.item_id);
  assert.ok(children.length >= 1, 'items in the subagent thread');
  assert.ok(children.every((p) => p.turn_id === task.turn_id));

  // The SDK hooks ran on the default options (settings hooks off): Claude
  // Code's disableAllHooks covers settings and plugin hooks, not these.
  const hooks = events.filter((e) => e.type === 'notice' && e.payload.code.startsWith('hook_')).map((e) => e.payload);
  for (const code of ['hook_subagent_start', 'hook_subagent_stop', 'hook_stop']) {
    assert.ok(hooks.some((n) => n.code === code), `a ${code} notice (got ${hooks.map((n) => n.code).join(', ') || 'none'})`);
  }
  assert.equal(hooks.find((n) => n.code === 'hook_subagent_start').data.agent_type, 'general-purpose');

  // Every request was answered once.
  const opened = events.filter((e) => e.type === 'request.opened').map((e) => e.payload.request_id);
  const resolved = events.filter((e) => e.type === 'request.resolved').map((e) => e.payload.request_id);
  assert.deepEqual([...resolved].sort(), [...opened].sort());
  assert.equal(new Set(resolved).size, resolved.length);

  return { items, thinking: items.filter((p) => p.kind === 'reasoning') };
}

test('the recorded live turn replays through the canonical path', async () => {
  const a = await playFixture(readSdkFixture('live-turn.ndjson'));
  const b = await playFixture(readSdkFixture('live-turn.ndjson'));
  assert.equal(a.length, 1);
  const { thinking } = checkTurn(a[0].events, RECORDED_DIR);
  assert.ok(thinking.length >= 1 && thinking.every((p) => p.text), 'a reasoning item with text');
  assert.deepEqual(a[0].events.map(withoutTimes), b[0].events.map(withoutTimes));
});

test('live: one real turn edits a file, runs Bash, keeps a todo list and starts a subagent', {
  skip: !LIVE && 'set CROW_LIVE_AGENT_SDK=1 to run (calls the model)',
  timeout: 5 * 60 * 1000,
}, async () => {
  const { query } = await import('@anthropic-ai/claude-agent-sdk');
  const dir = realpathSync(mkdtempSync(join(tmpdir(), 'crow-live-')));
  const file = join(dir, 'notes.txt');
  writeFileSync(file, 'color = blue\nsize = small\n');
  const claude = process.env.CROW_LIVE_CLAUDE || execFileSync('/usr/bin/which', ['claude'], { encoding: 'utf8' }).trim();
  const cwd = process.env.CROW_LIVE_CWD || dir;

  const recording = [];
  const events = [];
  const latest = new Map();
  let bridge;
  let finished;
  const turnDone = new Promise((resolve) => { finished = resolve; });

  // Answers every request: yes to anything inside the temp folder, no to the rest.
  function answer(req) {
    let command;
    if (req.kind === 'user_input') {
      command = { op: 'respond', request_id: req.request_id, decision: 'accept',
        answers: Object.fromEntries(req.questions.map((q) => [q.id, [q.options[0].label]])) };
    } else {
      const item = latest.get(req.item_id);
      const inside = !!item && JSON.stringify(item.input || {}).includes(dir);
      command = inside
        ? { op: 'respond', request_id: req.request_id, decision: 'accept' }
        : { op: 'respond', request_id: req.request_id, decision: 'decline', feedback: `Only work inside ${dir}.` };
    }
    recording.push({ command });
    const problem = bridge.handle(command);
    if (problem) throw new Error(problem);
  }

  function emit(e) {
    events.push(e);
    if (e.type === 'item.upserted') latest.set(e.payload.item_id, e.payload);
    if (e.type === 'request.opened') setImmediate(() => answer(e.payload));
    if (e.type === 'turn.completed') finished(e.payload);
  }

  // The real query, with every SDK message and permission callback written down.
  function recordingQuery(args) {
    const canUseTool = args.options.canUseTool;
    // The bridge's hooks, recorded as they run (fixtures replay them).
    const hooks = Object.fromEntries(Object.entries(args.options.hooks || {}).map(([name, matchers]) => [name,
      matchers.map((m) => ({ ...m, hooks: m.hooks.map((fn) => (input, toolUseID, opts) => {
        recording.push({ hook: { name, input } });
        return fn(input, toolUseID, opts);
      }) })),
    ]));
    const options = {
      ...args.options,
      hooks,
      canUseTool(toolName, input, opts) {
        const { signal, ...rest } = opts;
        recording.push({ can_use_tool: { tool_name: toolName, input, options: rest } });
        return canUseTool(toolName, input, opts);
      },
    };
    const q = query({ ...args, options });
    const frames = (async function* () { for await (const m of q) { recording.push({ sdk: m }); yield m; } })();
    return new Proxy(q, {
      get(target, prop) {
        if (prop === Symbol.asyncIterator) return () => frames;
        const v = Reflect.get(target, prop);
        return typeof v === 'function' ? v.bind(target) : v;
      },
    });
  }

  bridge = createCanonicalBridge({
    query: recordingQuery, emit, sessionId: randomUUID().toUpperCase(),
    options: {
      ...sidecarOptions({ cwd, claude, env: { ...process.env }, effort: 'high', thinkingDisplay: 'summarized' }),
      // Named, so the todo tools are there whatever the host's todo setting is,
      // and so the host's other tools stay out of the recording.
      tools: ['Agent', 'Bash', 'Edit', 'Glob', 'Grep', 'Read', 'TaskCreate', 'TaskGet', 'TaskList', 'TaskUpdate', 'TodoWrite', 'Write'],
      persistSession: false,
    },
  });
  const message = {
    op: 'message', command_id: randomUUID(),
    content: [
      `Work only on ${file}. Do these steps in order:`,
      '1. Start a todo list with one item per step below (TodoWrite, or TaskCreate if that is what you have), and mark each step done as you finish it.',
      '2. Change `color = blue` to `color = green` in that file with the Edit tool.',
      `3. Run \`cat ${file}\` with the Bash tool.`,
      '4. Start one general-purpose subagent with the Agent (Task) tool. Have it read the file with the Read tool and report the size value.',
      'Then reply with one short sentence.',
    ].join('\n'),
  };
  recording.push({ command: message });
  try {
    assert.equal(bridge.handle(message), null);
    await turnDone;
    await bridge.shutdown(5000);

    const { thinking } = checkTurn(events.filter((e) => e.type !== 'session.ended'), dir);
    assert.match(readFileSync(file, 'utf8'), /color = green/);
    if (!thinking.length) console.log('# note: this turn had no reasoning item');
  } finally {
    // Written even when the turn fails its checks: the recording is how to see why.
    if (process.env.CROW_LIVE_RECORD) {
      writeFileSync(process.env.CROW_LIVE_RECORD, cleanRecording(recording, { dir, cwd }).map((s) => JSON.stringify(s)).join('\n') + '\n');
    }
    rmSync(dir, { recursive: true, force: true });
  }
});
