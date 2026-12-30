const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// Dictation into New (dictation.js), through the real client scripts under
// jsdom with a fake microphone, recorder, decoder and crowd:
//   - the button shows only where crowd can transcribe, starts and stops, shows
//     that it is listening, and Esc stops it;
//   - the words go in at the caret and replace nothing; Start waits for them;
//   - every way out lets go of the microphone: stop, cancel, another page, the
//     time limit, a refused recorder;
//   - a refused microphone says how to allow it; a failed transcription keeps
//     the recording to try again;
//   - the words crowd hears show while you talk, and a live preview that fails
//     changes nothing else.
const epilogue = `
;globalThis.__t = {
  render(list){ sessions = list; sessionsLoaded = true; selectionMode = false; lastSidebarSig = null; renderSidebar(); },
  set rpc(v){ rpc = v; },
  get draft(){ return quickSpawnDraft; },
  get pending(){ return quickSpawnPending; },
  rerender(){ quickSpawnRerender(); },
  leave(){ selectedBoard = null; document.getElementById('board').innerHTML = ''; },
  open(o){ return openNewBox(o || {}); },
  confirms: [],
  stub(){
    selectSession = function () { selectedBoard = null; document.getElementById('board').innerHTML = ''; };
    alertModal = function () { return Promise.resolve(); };
    confirmModal = function (m) { globalThis.__t.confirms.push(m); return Promise.resolve(true); };
  },
};
`;
const dom = new JSDOM(
  `<!doctype html><html><body><div id="app"></div><div id="sidebar"></div>
   <header id="detail-header"></header><div id="tabbar"></div><div id="board"></div></body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
const { window } = dom;
// `/dictation/live`, and the audio graph that feeds it.
const lives = [];
const nodes = [];
let contexts = 0;  // dictation's, not the notification sound's
let workletFails = false;
window.WebSocket = function (url) {
  if (String(url).includes('/dictation/live')) {
    Object.assign(this, { url, readyState: 0, sent: [], closed: false,
      send(x) { this.sent.push(x); }, close() { this.closed = true; this.readyState = 3; } });
    lives.push(this);
    return this;
  }
  return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.TextEncoder = require('util').TextEncoder;
// Timers run by hand: `tick` the page's one-second clock, `expire` its waits.
let clock = 1000000;
window.Date.now = () => clock;
let timers = [];
let timerId = 0;
window.setInterval = (fn, ms) => { timers.push({ id: ++timerId, fn, ms, every: true }); return timerId; };
window.setTimeout = (fn, ms) => { timers.push({ id: ++timerId, fn, ms }); return timerId; };
window.clearInterval = window.clearTimeout = (id) => { timers = timers.filter((t) => t.id !== id); };
const ticking = () => timers.filter((t) => t.every && String(t.fn).includes('dictationCaret'));
function tick(ms) { clock += ms; for (const t of ticking()) t.fn(); }
function expire() { for (const t of timers.filter((x) => x.ms === 180000)) t.fn(); }
window.requestAnimationFrame = () => 0;
window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

// The microphone: `mics` are the tracks handed out, `live` those still on.
const mics = [];
const live = () => mics.filter((m) => m.on).length;
let askMic = async () => {};
const mediaDevices = {
  getUserMedia: async () => {
    await askMic();
    const track = { on: true, stop() { this.on = false; } };
    mics.push(track);
    return { getTracks: () => [track] };
  },
};
Object.defineProperty(window.navigator, 'mediaDevices', { configurable: true, value: mediaDevices });
let recorder = null;
let recorderRefuses = false;
let recorded = 'talk';
window.MediaRecorder = function () {
  if (recorderRefuses) throw Object.assign(new Error('no encoder'), { name: 'NotSupportedError' });
  recorder = this;
  this.state = 'inactive';
  this.mimeType = 'audio/webm';
  this.start = () => { this.state = 'recording'; };
  this.stop = () => {
    this.state = 'inactive';
    Promise.resolve().then(() => {
      this.ondataavailable({ data: new window.Blob(recorded ? [recorded] : []) });
      this.onstop();
    });
  };
};
window.Blob.prototype.arrayBuffer = async function () { return new ArrayBuffer(this.size); };
window.OfflineAudioContext = function (channels, length, rate) {
  this.decodeAudioData = async () => {
    if (rate !== 16000) throw new Error('wrong rate');
    // Two channels: out of range together, silent, and cancelling out.
    const c = [Float32Array.of(2, 0, 1), Float32Array.of(2, 0, -1)];
    return { length: 3, numberOfChannels: 2, getChannelData: (i) => c[i] };
  };
};

window.AudioContext = function () {
  this.state = 'running';
  this.audioWorklet = { addModule: async () => { contexts++; if (workletFails) throw new Error('no worklet'); } };
  this.createMediaStreamSource = () => ({ connect() {} });
  this.close = async () => { contexts--; };
};
window.AudioWorkletNode = function () { this.port = {}; this.connect = () => {}; nodes.push(this); };

const posts = [];
let offer = { available: true, needs_download: false };
let answer = async () => ({ status: 200, body: { text: 'the header overlaps' } });
window.fetch = async (url, opts) => {
  if (!String(url).startsWith('/dictation')) return { ok: true, status: 200, json: async () => ({}) };
  if (!opts.method) return { ok: true, status: 200, json: async () => Object.assign({}, offer) };
  posts.push({ url, body: opts.body });
  const aborted = new Promise((_, reject) => opts.signal.addEventListener('abort',
    () => reject(Object.assign(new Error('aborted'), { name: 'AbortError' }))));
  const { status, body } = await Promise.race([answer(), aborted]);
  return { ok: status === 200, status, json: async () => { if (!body) throw new Error('not JSON'); return body; } };
};

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
T.stub();

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}
async function drain() { for (let i = 0; i < 20; i++) await new Promise((r) => setImmediate(r)); }

const calls = [];
let refuse = null;
const server = {
  'workspace-list': () => ({ workspaces: [{ id: 'ws-1', name: 'Corveil' }] }),
  'defaults-get': () => ({ defaults: { manager_workspace: 'Corveil' } }),
  'workspace-repos': () => ({ workspace: 'Corveil', path: '/dev/Corveil', repos: [{ name: 'widgets', path: '/w' }] }),
  'list-sessions': () => ({ sessions: [], flags: {} }),
  'spawn-child': () => (refuse ? refuse() : { session_id: 's-new', name: 'widgets-x', agent_started: true }),
};
T.rpc = async (method, params) => {
  calls.push({ method, params: params || {} });
  return server[method] ? server[method](params || {}) : {};
};
const spawns = () => calls.filter((c) => c.method === 'spawn-child');

const doc = window.document;
const board = doc.getElementById('board');
const $ = (sel) => board.querySelector(sel);
const ta = () => $('.qs-prompt');
const mic = () => $('.nb-mic');
const plan = () => $('.nb-plan').textContent;
const note = () => ($('.nb-mic-note').hidden ? '' : $('.nb-mic-note').firstChild.textContent);
const noteButton = (text) => Array.from($('.nb-mic-note').querySelectorAll('button')).find((b) => b.textContent === text);
function type(text, caret) {
  ta().value = text;
  ta().dispatchEvent(new window.Event('input', { bubbles: true }));
  if (caret != null) ta().setSelectionRange(caret, caret);
}
function key(k, target) {
  const e = new window.KeyboardEvent('keydown', { key: k, bubbles: true, cancelable: true });
  (target || ta()).dispatchEvent(e);
  return e;
}
async function press() { mic().click(); await drain(); }
async function openNew() { T.open(); await drain(); }

(async () => {
  T.render([]);
  offer = { available: false, reason: 'Dictation needs macOS 26' };
  await openNew();
  check('hidden where crowd can’t transcribe', mic().hidden);
  T.leave();
  offer = { available: true, needs_download: false };
  await openNew();
  check('shown where it can', !mic().hidden && mic().getAttribute('aria-label') === 'Dictate');

  console.log('\nListening');
  type('Fix it. Then test', 7);
  await press();
  check('says plainly that it listens', mic().classList.contains('nb-mic-on')
    && mic().getAttribute('aria-pressed') === 'true' && plan().startsWith('Listening.') && live() === 1);
  tick(65000);
  check('and for how long', $('.nb-mic-time').textContent === '1:05');
  check('Start waits', $('.qs-send').disabled);
  key('Enter');
  await drain();
  check('so does Enter', !spawns().length);
  let release;
  answer = () => new Promise((r) => { release = () => r({ status: 200, body: { text: ' the header overlaps ' } }); });
  const esc = key('Escape', doc.body);
  await drain();
  check('Esc stops it, and lets go of the microphone', esc.defaultPrevented && live() === 0 && !ticking().length);
  check('Start still waits for the last words', $('.qs-send').disabled && plan().startsWith('Writing down'));
  type('Fix it. Then test it', 7);
  release();
  await drain();
  check('they land at the caret, spaced, and keep what was typed since', ta().value === 'Fix it. the header overlaps Then test it'
    && T.draft.text === ta().value && ta().selectionStart === 'Fix it. the header overlaps'.length);
  check('and Start is back', !$('.qs-send').disabled && !mic().classList.contains('nb-mic-on'));
  check('crowd got 16-bit mono samples in this browser’s language', posts[0].url === '/dictation?locale=en-US'
    && Array.from(posts[0].body).join() === '32767,0,0' && posts[0].body.BYTES_PER_ELEMENT === 2);

  answer = async () => ({ status: 200, body: { text: 'words' } });
  type('replace me', 0);
  ta().setSelectionRange(0, 7);
  await press(); await press();
  check('a selection is kept: they go after it', ta().value === 'replace words me');
  answer = async () => ({ status: 200, body: { text: '修正してください' } });
  type('ab', 1);
  await press(); await press();
  check('Japanese gets no spaces', ta().value === 'a修正してくださいb');

  console.log('\nWords while you talk');
  const heard = () => ($('.nb-mic-heard').hidden ? '' : $('.nb-mic-heard').textContent);
  const say = (s, text) => s.onmessage({ data: JSON.stringify({ text }) });
  answer = () => new Promise((r) => { release = () => r({ status: 200, body: { text: 'The header.' } }); });
  type('Fix');
  await press();
  let socket = lives[lives.length - 1];
  const hear = (x) => nodes[nodes.length - 1].port.onmessage({ data: x });
  hear('a');
  socket.readyState = 1; socket.onopen();
  hear('b');
  check('samples go to crowd as they come, also from before it answered', socket.sent.join() === 'a,b'
    && socket.url === 'ws://localhost/dictation/live?locale=en-US');
  check('nothing shows before the first word', heard() === '');
  say(socket, 'the');
  check('the words show as they are heard', heard() === 'the');
  say(socket, 'the header');
  check('and are corrected in place, outside the text', heard() === 'the header' && ta().value === 'Fix');
  await press();
  check('stopping closes the live side, and the words stay until the text has them',
    socket.closed && contexts === 0 && heard() === 'the header');
  release(); await drain();
  check('then the whole recording’s words replace them', heard() === '' && ta().value === 'Fix The header.');
  answer = async () => ({ status: 200, body: { text: 'words' } });
  type('');
  await press();
  socket = lives[lives.length - 1];
  say(socket, 'half a');
  socket.onclose();
  check('a crowd that hangs up leaves no stale words, and still listens', heard() === '' && contexts === 0
    && live() === 1 && plan().startsWith('Listening'));
  await press();
  check('and the words still land', ta().value === 'words');
  workletFails = true;
  type('');
  await press(); await press();
  check('as they do where the browser can’t', ta().value === 'words' && contexts === 0);
  workletFails = false;
  const opened = lives.length;
  offer = { available: true, needs_download: true };
  T.leave(); await openNew();
  type('');
  await press(); await press();
  check('a model still to download waits for the stop', lives.length === opened && ta().value === 'words');
  offer = { available: true, needs_download: false };
  T.leave(); await openNew();

  // The audio-thread half, at a microphone's usual 48 kHz.
  let Processor;
  const out = [];
  vm.runInNewContext(require('fs').readFileSync(
    require('path').join(__dirname, '../Sources/CrowDaemon/Resources/web/dictation-worklet.js'), 'utf8'), {
    sampleRate: 48000,
    AudioWorkletProcessor: class { constructor() { this.port = { postMessage: (b) => out.push(new Int16Array(b)) }; } },
    registerProcessor: (_, c) => { Processor = c; },
  });
  const processor = new Processor();
  // Two channels that average to 0.5, for just over 0.2 s.
  for (let i = 0; i < 76; i++) processor.process([[new Float32Array(128).fill(1), new Float32Array(128)]]);
  check('0.2 s of 48 kHz stereo is 3200 mono samples', out.length === 1 && out[0].length === 3200
    && out[0].every((x) => x === 16383));
  check('no input is no trouble', processor.process([[]]) === true);

  console.log('\nLetting go of the microphone');
  answer = async () => ({ status: 200, body: { text: 'words' } });
  let allow;
  askMic = () => new Promise((r) => { allow = r; });
  type('');
  await press();
  check('asking says so', plan().startsWith('Waiting for the microphone'));
  await press();
  allow(); await drain();
  check('cancelled while the browser asks: a late yes is let go', live() === 0 && T.draft.dictation === null);
  askMic = async () => {};
  await press();
  T.leave();
  tick(1000); await drain();
  check('leaving New stops it', live() === 0);
  await openNew();
  check('and its words are in the box', ta().value === 'words');
  type('');
  await press();
  tick(5 * 60 * 1000); await drain();
  check('five minutes is the limit, and nothing said is lost', live() === 0 && ta().value === 'words');
  type('');
  await press();
  recorder.stop(); await drain();
  check('an unplugged microphone keeps what it heard', live() === 0 && ta().value === 'words');
  recorderRefuses = true;
  await press();
  check('a recorder that won’t start lets go too', live() === 0 && /no encoder/.test(note()));
  recorderRefuses = false;
  noteButton('Dismiss').click();
  check('Dismiss clears it', note() === '');

  console.log('\nRefused');
  askMic = async () => { throw Object.assign(new Error('denied'), { name: 'NotAllowedError' }); };
  await press();
  check('a browser says where to allow it', /settings for this site/.test(note()) && !$('.qs-send').disabled);
  window.__TAURI__ = {};
  await press();
  check('the desktop app names System Settings', /Turn on Crow in System Settings/.test(note()));
  delete window.__TAURI__;
  askMic = async () => { throw Object.assign(new Error('x'), { name: 'NotFoundError' }); };
  await press();
  check('no microphone', note() === 'No microphone was found.');
  askMic = async () => {};
  Object.defineProperty(window.navigator, 'mediaDevices', { configurable: true, value: undefined });
  window.isSecureContext = false;
  await press();
  check('plain http says why', /plain http/.test(note()));
  Object.defineProperty(window.navigator, 'mediaDevices', { configurable: true, value: mediaDevices });

  console.log('\nWhen crowd can’t');
  answer = async () => ({ status: 502, body: { error: 'The speech model couldn\'t be downloaded: offline' } });
  type('Keep');
  await press(); await press();
  check('its reason is shown and the text kept', /model couldn't be downloaded: offline/.test(note()) && ta().value === 'Keep');
  check('the microphone waits until the recording is settled', mic().disabled);
  answer = async () => ({ status: 200, body: { text: 'this' } });
  noteButton('Try again').click(); await drain();
  check('Try again sends the same recording', ta().value === 'Keep this' && note() === '');
  answer = async () => ({ status: 401, body: null });
  await press(); await press();
  check('signed out says so', /sign in again/.test(note()));
  noteButton('Discard the recording').click();
  check('Discard drops it', T.draft.dictation === null && !mic().disabled);
  answer = () => new Promise(() => {});
  await press(); await press();
  key('Escape'); await drain();
  check('Esc gives up waiting, and keeps the recording', /you stopped it/.test(note()) && !!noteButton('Try again'));
  noteButton('Try again').click(); await drain();
  expire(); await drain();
  check('a crowd that never answers doesn’t hold Start for good', /took too long/.test(note()) && !$('.qs-send').disabled);
  noteButton('Discard the recording').click();
  answer = async () => ({ status: 200, body: { text: '' } });
  await press(); await press();
  check('silence says so', /No words were heard/.test(note()) && !noteButton('Try again'));
  recorded = '';
  const sent = posts.length;
  await press(); await press();
  check('an empty recording isn’t sent', posts.length === sent && /No words were heard/.test(note()));
  recorded = 'talk';

  console.log('\nOther starts');
  answer = async () => ({ status: 200, body: { text: 'second' } });
  type('first');
  let reject;
  refuse = () => new Promise((_, r) => { reject = r; });
  $('.qs-send-next').click(); await drain();
  await press();
  reject(Object.assign(new Error('no'), { code: -32000 })); await drain();
  check('a refused background start doesn’t come back into the box you dictate in',
    ta().value === '' && T.pending.length === 1 && T.pending[0].state === 'failed');
  await press();
  check('the words are the new box’s alone', ta().value === 'second');
  await press();
  T.confirms.length = 0;
  T.open({ text: '/crow-cascade-epic x' }); await drain();
  check('replacing the text asks, then lets go', T.confirms.length === 1 && live() === 0
    && T.draft.dictation === null && ta().value === '/crow-cascade-epic x');

  console.log(failed ? `\n${failed} FAILED` : '\nall ok');
  process.exit(failed ? 1 : 0);
})();
