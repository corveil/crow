// The runner's copies of images an agent opened (image-files.mjs), and the
// tool items that name them, for each harness's translator.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import { join } from 'node:path';
import { createHash } from 'node:crypto';
import { createAcpTranslator } from './acp-events.mjs';
import { createCodexTranslator } from './codex-events.mjs';
import { MAX_VIEWED_IMAGE_BYTES, imageRefs, viewedImageSaver } from './image-files.mjs';
import { createOpencodeTranslator } from './opencode-events.mjs';
import { createRuntimeTranslator } from './runtime-events.mjs';
import { contractErrors } from './fixtures/acp/harness.mjs';
import { mockProfile } from './fixtures/acp/profiles.mjs';
import { SESSION_ID } from './fixtures/harness.mjs';

const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==', 'base64');
const NAME = `viewed-${createHash('sha256').update(PNG).digest('hex').slice(0, 32)}.png`;
const REF = { media_type: 'image/png', byte_length: PNG.length, sha256: createHash('sha256').update(PNG).digest('hex'), name: NAME };

function folder(t) {
  const root = fs.mkdtempSync(join(os.tmpdir(), 'crow-images-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  return { root, dir: join(root, 'artifacts') };
}

test('an image is kept once under its content\'s name, from its bytes or its path', (t) => {
  const { root, dir } = folder(t);
  const save = viewedImageSaver(dir);
  assert.deepEqual(save({ data: PNG.toString('base64') }), REF);
  assert.deepEqual(fs.readFileSync(join(dir, NAME)), PNG);
  const path = join(root, 'shot.txt'); // the bytes say what it is, not the name
  fs.writeFileSync(path, PNG);
  assert.deepEqual(save({ path }), REF);
  assert.deepEqual(fs.readdirSync(dir), [NAME]);
});

test('what isn\'t an image, is too large, or can\'t be read is left out, and never throws', (t) => {
  const { root, dir } = folder(t);
  const save = viewedImageSaver(dir);
  const secret = join(root, 'secret.png');
  fs.writeFileSync(secret, 'API_KEY=x');
  const big = join(root, 'big.png');
  fs.writeFileSync(big, PNG);
  fs.truncateSync(big, MAX_VIEWED_IMAGE_BYTES + 1);
  const fifo = join(root, 'fifo.png');
  execFileSync('mkfifo', [fifo]);
  for (const from of [{ path: secret }, { path: big }, { path: fifo }, { path: root }, { path: join(root, 'none.png') },
    { path: 'shot.png' }, { path: '' }, { data: '' }, { data: 'PHN2Zz4=' }, {}, undefined]) assert.equal(save(from), null, JSON.stringify(from));
  assert.equal(fs.existsSync(dir), false, 'nothing was written');
  for (const none of [undefined, '', 'relative']) assert.equal(viewedImageSaver(none)({ data: PNG.toString('base64') }), null);
});

test('a link in place of the folder, or of the file, is never written through', (t) => {
  const { root, dir } = folder(t);
  const outside = join(root, 'outside');
  fs.mkdirSync(outside);
  fs.symlinkSync(outside, dir);
  assert.equal(viewedImageSaver(dir)({ data: PNG.toString('base64') }), null);
  assert.deepEqual(fs.readdirSync(outside), []);
  const real = join(root, 'real');
  const victim = join(root, 'victim');
  fs.mkdirSync(real);
  fs.writeFileSync(victim, 'keep');
  fs.symlinkSync(victim, join(real, NAME));
  viewedImageSaver(real)({ data: PNG.toString('base64') });
  assert.equal(fs.readFileSync(victim, 'utf8'), 'keep');
});

test('imageRefs drops what wasn\'t kept and repeats, and is undefined for none', () => {
  assert.deepEqual(imageRefs([null, REF, REF]), [REF]);
  assert.equal(imageRefs([null]), undefined);
});

/** The last snapshot of the one tool call `events` hold, checked against the contract. */
function call(events) {
  for (const e of events) assert.equal(contractErrors(e), null);
  return events.filter((e) => e.type === 'item.upserted' && e.payload.kind === 'tool_call').at(-1).payload;
}

test('Claude: a Read\'s image is on its item; another tool\'s, or a failed Read\'s, isn\'t', (t) => {
  const save = viewedImageSaver(folder(t).dir);
  const run = (name, isError = false) => {
    const events = [];
    const tr = createRuntimeTranslator({ sessionId: SESSION_ID, emit: (e) => events.push(e), saveImage: save });
    const id = '6f1c5cde-0000-4000-8000-000000000001';
    tr.frame({ type: 'system', subtype: 'init', session_id: id, cwd: '/w', model: 'm', permissionMode: 'default', tools: [], uuid: id });
    tr.frame({ type: 'assistant', uuid: id, session_id: id, parent_tool_use_id: null,
      message: { id: 'msg_1', role: 'assistant', content: [{ type: 'tool_use', id: 'toolu_1', name, input: { file_path: '/w/shot.png' } }] } });
    tr.frame({ type: 'user', uuid: id, session_id: id, parent_tool_use_id: null, message: { role: 'user', content: [{
      type: 'tool_result', tool_use_id: 'toolu_1', is_error: isError,
      content: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: PNG.toString('base64') } }] }] } });
    return call(events);
  };
  const read = run('Read');
  assert.equal(read.status, 'completed');
  assert.deepEqual(read.images, [REF]);
  assert.equal(read.output_text, '[image]');
  assert.equal(run('mcp__chrome__computer').images, undefined);
  assert.equal(run('Read', true).images, undefined);
});

test('Codex: a viewed image is read from its path once the call is done', (t) => {
  const { root, dir } = folder(t);
  const path = join(root, 'shot.png');
  const events = [];
  const tr = createCodexTranslator({ sessionId: SESSION_ID, emit: (e) => events.push(e), saveImage: viewedImageSaver(dir) });
  tr.sessionStarted({ threadId: 'th1', model: 'm', permissionMode: 'default', cwd: root, harnessVersion: '0.171.0' });
  tr.userMessage({ commandId: '0a1b2c3d-0000-4000-8000-000000000001', text: 'look', images: [], delivery: 'start', wait: false });
  const note = (method, params) => tr.notification(method, { threadId: 'th1', turnId: 'T1', ...params });
  note('turn/started', { turn: { id: 'T1', status: 'inProgress' } });
  const item = { type: 'imageView', id: 'v1', path };
  note('item/started', { item });
  assert.equal(call(events).images, undefined);
  fs.writeFileSync(path, PNG);
  note('item/completed', { item });
  assert.deepEqual(call(events).images, [REF]);
});

test('OpenCode: a read\'s data URL is kept', (t) => {
  const events = [];
  const tr = createOpencodeTranslator({ sessionId: SESSION_ID, emit: (e) => events.push(e), saveImage: viewedImageSaver(folder(t).dir) });
  tr.sessionStarted({ conversationId: 'ses_1', cwd: '/w' });
  const emit = (type, data) => tr.event({ type, data: { sessionID: 'ses_1', assistantMessageID: 'msg_a', ...data } });
  emit('session.step.started', {});
  emit('session.tool.input.started', { id: 'c1', name: 'read' });
  emit('session.tool.called', { id: 'c1', input: { path: '/w/shot.png' } });
  emit('session.tool.success', { id: 'c1', content: [{ type: 'file', mime: 'image/png', uri: `data:image/png;base64,${PNG.toString('base64')}` }] });
  assert.deepEqual(call(events).images, [REF]);
});

test('ACP: a read\'s image content is kept', (t) => {
  const events = [];
  const tr = createAcpTranslator({ profile: mockProfile({}), sessionId: SESSION_ID, emit: (e) => events.push(e), saveImage: viewedImageSaver(folder(t).dir) });
  tr.sessionStarted({ conversationId: 's1', cwd: '/w', fresh: true });
  tr.openTurn(tr.userMessage({ commandId: 'm1', text: 'look', images: [], delivery: 'start' }), 'm1');
  const up = (update) => tr.event('session/update', { sessionId: 's1', update });
  up({ sessionUpdate: 'tool_call', toolCallId: 'c1', title: 'Read shot.png', kind: 'read', status: 'in_progress', locations: [{ path: '/w/shot.png' }] });
  up({ sessionUpdate: 'tool_call_update', toolCallId: 'c1', status: 'completed',
    content: [{ type: 'content', content: { type: 'image', mimeType: 'image/png', data: PNG.toString('base64') } }] });
  assert.deepEqual(call(events).images, [REF]);
});
