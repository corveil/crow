// A real agent's ACP traffic (fixtures/grok, crow#2040) through the whole
// bridge (crow#2041): client, translator, requests and history. The profile
// (fixtures/acp/profiles.mjs) has just enough of that agent's ways to read it.

import test from 'node:test';
import assert from 'node:assert/strict';
import { contractErrors, playRecording, recordings } from './fixtures/acp/harness.mjs';
import { recordedProfile } from './fixtures/acp/profiles.mjs';

const profile = recordedProfile();
const FINAL = ['completed', 'failed', 'cancelled', 'interrupted'];
const play = (file, more) => playRecording(file, { profile, ...more });
const both = (scenario) => ['1.0.122', '2.0.31'].map((v) => `${v}/${scenario}.ndjson`);
const statuses = (t) => t.ofType('turn.completed').map((p) => p.status);

test('every recording: valid events, a turn for each prompt, and nothing left open', async () => {
  assert.equal(recordings().length, 29);
  for (const { file } of recordings()) {
    const t = await play(file);
    if (file === '2.0.31/session-in-use.ndjson') {
      assert.match(t.loadError.message, /^Recorded couldn't resume conversation \S+: .*is open in another grok process/);
      assert.deepEqual(t.events, []);
      continue;
    }
    assert.deepEqual(t.events.map(contractErrors).filter(Boolean), [], file);
    assert.deepEqual(t.events.map((e) => e.runner_seq), t.events.map((_, i) => i + 1), file);
    assert.equal(t.ofType('turn.started').length, t.agent.got('session/prompt').length, file);
    assert.equal(statuses(t).length, t.ofType('turn.started').length, file);
    assert.deepEqual(t.rows.filter((r) => !FINAL.includes(r.status)), [], file);
    assert.equal(t.bridge.pendingCount, 0, file);
    assert.deepEqual(t.bridge.translator.held, { items: 0, coalescing: 0, streams: 0, requests: 0, children: 0, unclaimed: 0 }, file);
  }
});

test('every notification sent twice lands on the same rows', async () => {
  for (const file of ['edits-for-session', 'subagent', 'rejection', 'turn', 'plan-mode'].flatMap(both)) {
    const once = await play(file);
    const twice = await play(file, { twice: true });
    // Text with no id of its own can't be told from new text; 1.0.122 numbers its updates, so there nothing doubles.
    const numbered = file.startsWith('1.');
    const shown = (t) => t.rows.map((r) => (r.kind === 'assistant_message' && !numbered ? { ...r, text: '' } : r));
    assert.deepEqual(shown(twice), shown(once), file);
    assert.deepEqual(twice.notices(), once.notices(), file);
  }
});

test('a turn with an approval, a question, a steer and two interrupts', async () => {
  for (const file of both('turn')) {
    const t = await play(file);
    assert.deepEqual(statuses(t).slice(-3), ['interrupted', 'interrupted', 'completed'], file);
    const steer = t.rows.find((r) => r.delivery === 'steer');
    assert.equal(steer.status, 'completed');
    assert.equal(t.ofType('turn.started').filter((p) => p.turn_id === steer.turn_id).length, 1, 'the steer is in a turn that has another message');
    assert.ok(t.ofType('turn.completed').every((p) => p.status !== 'completed' || p.usage.total_input_tokens > 0));
    const [asked] = t.ofType('request.opened').filter((r) => r.kind === 'user_input');
    assert.deepEqual(t.ofType('request.resolved').find((r) => r.request_id === asked.request_id).answers, { q0: ['Blue'] });
  }
});

test('a subagent\'s rows are under its call, and its end isn\'t the turn\'s', async () => {
  for (const file of both('subagent')) {
    const t = await play(file);
    const call = t.rows.find((r) => r.tool_kind === 'task');
    const under = t.rows.filter((r) => r.parent_item_id);
    assert.deepEqual(under.map((r) => [r.kind, r.parent_item_id]), [['tool_call', call.item_id], ['assistant_message', call.item_id]], file);
    assert.deepEqual(statuses(t), ['completed']);
    // Its approval came under the parent's session, and is about its own command.
    assert.equal(t.ofType('request.opened')[1].item_id, under[0].item_id);
    assert.equal(t.rows.at(-1).text, 'main done');
  }
});

test('a rejection ends the turn, and says what the next message is read as', async () => {
  for (const file of both('rejection')) {
    const t = await play(file);
    assert.deepEqual(statuses(t), ['interrupted', 'completed'], file);
    assert.equal(t.rows.find((r) => r.kind === 'tool_call').status, 'cancelled');
    assert.match(t.ofType('request.opened')[0].reason, /Declining ends Recorded's turn/);
    assert.equal(t.notices('turn_ended_by_decline').length, 1);
  }
});

test('failures have their class, and an exit in a turn is named', async () => {
  for (const file of both('failed-requests')) {
    const t = await play(file);
    assert.deepEqual(t.ofType('turn.completed').filter((p) => p.failure).map((p) => p.failure.class).slice(0, 3), ['permission_error', 'permission_error', 'validation_error'], file);
    assert.ok(t.notices('api_retry').length);
  }
  for (const file of both('brief-and-compaction')) {
    const t = await play(file);
    assert.equal(statuses(t).at(-1), 'interrupted');
    assert.equal(t.notices('compacted').length, 1);
    assert.match(t.notices('agent_exited')[0].text, /was killed by SIGKILL/);
    assert.equal(t.fatal.length, 1);
  }
});

test('session/load replays into an import: each turn once, the cut one interrupted', async () => {
  for (const file of both('load')) {
    const t = await play(file);
    const h = await t.bridge.importHistory().catch((e) => e);
    // It is read from the recording once more: a bridge gives its replay once, right after load.
    assert.ok(h.events, String(h));
    assert.deepEqual(h.events.map(contractErrors).filter(Boolean), [], file);
    const turns = h.events.filter((e) => e.type === 'turn.completed');
    assert.equal(turns.length, h.turnsTotal);
    assert.ok(h.turnsTotal >= 6, `${h.turnsTotal}`);
    assert.ok(turns.every((e) => e.payload.imported === true));
    const asked = h.events.filter((e) => e.payload.kind === 'user_message').map((e) => e.payload.text);
    assert.equal(asked.at(-1), 'mid turn kill');
    for (let i = 1; i < h.events.length; i += 1) assert.ok(h.events[i].at >= h.events[i - 1].at);
    // Its live turn isn't among them.
    assert.deepEqual(t.rows.filter((r) => r.kind === 'user_message').map((r) => r.text), ['what code?']);
  }
  const t = await play('2.0.31/load.ndjson');
  const h = await t.bridge.importHistory();
  assert.equal(h.events.at(-1).payload.status, 'interrupted');
});

test('the brief goes in the profile\'s own field, and in no message', async () => {
  const t = await play('2.0.31/turn.ndjson');
  assert.match(t.agent.got('session/new')[0]._meta.rules, /Crow's Inbox/);
  assert.equal(t.agent.got('session/new')[0].systemPrompt, undefined);
  assert.doesNotMatch(JSON.stringify(t.agent.got('session/prompt')), /Crow's Inbox/);
  const r = await play('2.0.31/resume.ndjson');
  assert.match(r.agent.got('session/resume')[0]._meta.rules, /Crow's Inbox/);
});
