// What an ACP agent asks (crow#2041): which decisions its options are, what
// the operator reads, and forms as questions.

import test from 'node:test';
import assert from 'node:assert/strict';
import { answerFor, describeAcpRequest, describeElicitation, describePermission } from './acp-requests.mjs';
import { mockProfile } from './fixtures/acp/profiles.mjs';

const profile = mockProfile();
const option = (optionId, kind) => ({ optionId, name: `Name of ${optionId}`, kind });
const ask = (options, toolCall = {}) => ({ sessionId: 's1', toolCall: { toolCallId: 'c1', title: 'make', kind: 'execute', rawInput: { command: 'make' }, ...toolCall }, options });

test('a decision is offered only when the agent has an option for it', () => {
  const offered = (options, p = profile) => describePermission(p, ask(options)).offered;
  assert.deepEqual(offered([option('a', 'allow_once'), option('b', 'reject_once')]), ['accept', 'decline', 'cancel']);
  assert.deepEqual(offered([option('a', 'allow_once'), option('w', 'allow_always'), option('session', 'allow_always')]), ['accept', 'accept_for_session', 'accept_always', 'cancel']);
  assert.deepEqual(offered([option('w', 'allow_always')], mockProfile({ optionScope: () => null })), ['cancel'], 'hidden by the profile');
  assert.deepEqual(offered([option('w', 'allow_always')], mockProfile({ optionScope: undefined })), ['accept_always', 'cancel']);
  for (const damaged of [undefined, 'x', [null, {}, { kind: 'allow_once' }, option('z', 'allow_maybe')]]) assert.deepEqual(offered(damaged), ['cancel']);
});

test('a "no" that lasts is used when there is no other, and the request says it lasts', () => {
  const d = describePermission(profile, ask([option('a', 'allow_once'), option('never', 'reject_always')]));
  assert.match(d.reason, /Declining lasts too: “Name of never”/);
  assert.equal(d.answer('decline').result.outcome.optionId, 'never');
  const both = describePermission(profile, ask([option('never', 'reject_always'), option('no', 'reject_once')]));
  assert.doesNotMatch(both.reason, /lasts/);
  assert.equal(both.answer('decline').result.outcome.optionId, 'no');
});

test('the reason has the whole request, and what "always" means in the agent\'s words', () => {
  const d = describePermission(profile, ask([option('a', 'allow_once'), option('w', 'allow_always'), option('session', 'allow_always')], {
    name: 'shell', title: 'Run the build', rawInput: { command: ['bash', '-lc', 'make all'], cwd: '/work' }, content: [{ type: 'content', content: { type: 'text', text: 'Checks the change' } }],
  }));
  assert.equal(d.command, 'make all');
  assert.equal(d.reason, ['Run the build', 'Checks the change', 'Command: make all', 'Working directory: /work', 'For the session: “Name of session”.', 'With accept_always, for good: “Name of w”.'].join('\n'));
  const file = describePermission(profile, ask([], { title: 'Write', kind: 'edit', rawInput: {}, content: [{ type: 'diff', path: '/a', oldText: '', newText: 'x' }], locations: [{ path: '/a' }, { path: '/b' }] }));
  assert.deepEqual([file.kind, file.reason], ['file_change', 'Files: /a, /b']);
  const other = describePermission(profile, ask([], { kind: 'other', title: 'Call it', rawInput: { q: 1 } }));
  assert.match(other.reason, /Arguments: \{"q":1\}/);
});

test('what earlier updates said of the call fills in what the request leaves out', () => {
  const d = describeAcpRequest(profile, 'session/request_permission', { sessionId: 's1', toolCall: { toolCallId: 'c1' }, options: [] },
    { callOf: (session, id) => (session === 's1' && id === 'c1' ? { kind: 'execute', rawInput: { command: 'rm x' } } : null) });
  assert.deepEqual([d.kind, d.command, d.supportsFeedback], ['command', 'rm x', false]);
  const empty = describeAcpRequest(profile, 'session/request_permission', undefined);
  assert.deepEqual([empty.kind, empty.offered], ['permission', ['cancel']]);
});

test('the session that asks can be another than the one it came under', () => {
  const p = mockProfile({ requestSession: (x) => x.from });
  assert.equal(describeAcpRequest(p, 'session/request_permission', { ...ask([]), from: 'kid' }).session, 'kid');
  assert.equal(describeAcpRequest(p, 'session/request_permission', ask([])).session, 's1');
});

test('a method nobody handles is null, also one an object has by nature', () => {
  for (const method of ['fs/read_text_file', '_vendor/x', 'constructor', 'toString']) assert.equal(describeAcpRequest(profile, method, {}), null);
});

const form = (properties, required = [], more = {}) => ({ sessionId: 's1', mode: 'form', message: 'Pick.', requestedSchema: { type: 'object', properties, required }, ...more });
const field = { type: 'string', title: 'Name' };

test('a form is a question when each field needs an answer, else a form that shows which don\'t', () => {
  assert.equal(describeElicitation(profile, form({ a: field })).kind, 'user_input');
  assert.equal(describeElicitation(profile, form({ a: field, b: field }, ['a', 'b'])).kind, 'user_input');
  const mixed = describeElicitation(profile, form({ a: field, b: { type: 'boolean', default: true } }, ['a']));
  assert.deepEqual([mixed.kind, mixed.offered, mixed.reason], ['mcp_elicitation', ['decline', 'cancel'], 'Pick.']);
  assert.deepEqual(mixed.answer('accept', { answers: { a: ['x'] } }).result, { action: 'accept', content: { a: 'x', b: true } });
  assert.match(mixed.answer('accept', {}).error, /answer a/);
  const optional = describeElicitation(profile, form({ a: field, b: field }));
  assert.deepEqual(optional.offered, ['accept', 'decline', 'cancel']);
  assert.deepEqual(optional.answer('accept', {}), { result: { action: 'accept', content: {} }, decision: 'accept' });
  assert.deepEqual(describeElicitation(profile, form({})).offered, ['accept', 'decline', 'cancel']);
});

test('a form with one unnamed field asks its message; a page or a damaged form isn\'t asked', () => {
  assert.equal(describeElicitation(profile, form({ answer: { type: 'string' } })).questions[0].question, 'Pick.');
  for (const p of [{ mode: 'url', url: 'https://x' }, { mode: 'form' }, { mode: 'form', requestedSchema: [] }, { mode: '_new', requestedSchema: {} }]) assert.equal(describeElicitation(profile, p), null);
});

test('a field for the operator\'s own words is part of its question, not one of its own', () => {
  const own = mockProfile({ ownWordsField: (key) => (key.endsWith('_other') ? null : `${key}_other`) });
  const choice = { type: 'string', title: 'Color', enum: ['red', 'blue'] };
  const many = { type: 'array', title: 'Sizes', items: { type: 'string', enum: ['S', 'M'] } };
  const words = { type: 'string', title: 'Other' };
  const d = describeElicitation(own, form({ q0: choice, q0_other: words, q1: many, q1_other: words }));
  assert.equal(d.kind, 'user_input');
  assert.deepEqual(d.questions.map((q) => q.id), ['q0', 'q1']);
  const content = (answers) => d.answer('accept', { answers }).result.content;
  assert.deepEqual(content({ q0: ['red'], q1: ['S', 'M'] }), { q0: 'red', q1: ['S', 'M'] });
  assert.deepEqual(content({ q0: ['teal'], q1: ['S', 'XXL'] }), { q0_other: 'teal', q1: ['S'], q1_other: 'XXL' });
  assert.deepEqual(d.answer('accept', { answers: { q0: ['teal'], q1: ['XXL'] } }).answers, { q0: ['teal'], q1: ['XXL'] }, 'the row shows what was said');
  assert.match(d.answer('accept', { answers: { q0: ['red'] } }).error, /unanswered/);
  // Without the hook, or without such a field in the form, nothing changes.
  assert.equal(describeElicitation(profile, form({ q0: choice, q0_other: words })).questions.length, 2);
  assert.deepEqual(describeElicitation(own, form({ q0: choice })).answer('accept', { answers: { q0: ['red'] } }).result.content, { q0: 'red' });
});

test('answers: by id or by the question\'s words; a cancel also stops the turn', () => {
  const d = describeAcpRequest(profile, 'elicitation/create', form({ a: field, b: { type: 'integer' } }, ['a', 'b']));
  assert.deepEqual(answerFor(d, { answers: { a: ['x'], b: ['2'] } }).result, { action: 'accept', content: { a: 'x', b: 2 } });
  assert.deepEqual(answerFor(d, { answers: { 'Pick.\n\nName': ['x'], b: '2' } }).result.content, { a: 'x', b: 2 });
  assert.match(answerFor(d, { answers: { a: ['x'], b: ['two'] } }).error, /isn't an integer/);
  assert.match(answerFor(d, { decision: 'accept' }).error, /answers must be an object/);
  assert.match(answerFor(d, {}).error, /decision must be one of/);
  assert.deepEqual(answerFor(d, { decision: 'cancel' }), { result: { action: 'cancel' }, decision: 'cancel', interrupt: true });
  assert.equal(answerFor(describePermission(profile, ask([option('session', 'allow_always')])), { decision: 'acceptForSession' }).decision, 'accept_for_session');
});
