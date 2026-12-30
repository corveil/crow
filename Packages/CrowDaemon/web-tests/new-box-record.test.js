const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// Recording the screen in New (new-box-record.js), through the real client
// scripts under jsdom with a fake capture, recorder, <video> and server:
//   - Record asks for the screen, then the microphone; a bar shows on every
//     page while it is on; Start waits for it;
//   - stopped, it uploads and shows its length, plays, and goes with its
//     transcript and stills;
//   - it stops at the limit, when sharing ends, and when the box is given
//     another start's files;
//   - a refusal, a discard, no transcript, no stills and a failed upload;
//   - a transcript or a still's upload that never ends doesn't hold Start.
const epilogue = `
;globalThis.__t = {
  render(list){ sessions = list; sessionsLoaded = true; selectionMode = false; lastSidebarSig = null; renderSidebar(); },
  set rpc(v){ rpc = v; },
  get draft(){ return quickSpawnDraft; },
  get pending(){ return quickSpawnPending; },
  recordOn(){ return newBoxRecordOn(); },
  clock(s){ return newBoxClock(s); },
  times(s){ return newBoxStillTimes(s); },
  tick(){ if (newBoxRecording) newBoxRecordTick(newBoxRecording); },
  light: [],
  rerender(){ quickSpawnRerender(); },
  plan(d){ return newBoxPlan(d); },
  leave(){ selectedBoard = null; },
  back(){ selectedBoard = 'new-session'; },
  opened: [], alerts: [], asked: [], yes: true,
  stub(){
    const t = globalThis.__t;
    selectSession = function (id) { t.opened.push(id); selectedBoard = null; document.getElementById('board').innerHTML = ''; };
    alertModal = function (m) { t.alerts.push(m); return Promise.resolve(); };
    confirmModal = function (m) { t.asked.push(m); return Promise.resolve(t.yes); };
    openLightbox = function (url, name, kind) { t.light.push([url, name, kind]); };
  },
};
`;
const dom = new JSDOM(
  `<!doctype html><html><body><div id="app"></div><div id="sidebar"></div>
   <header id="detail-header"></header><div id="tabbar"></div><div id="board"></div></body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.TextEncoder = require('util').TextEncoder;
window.setInterval = () => 0;
// The five-minute deadline is kept, for the test to run.
let deadline = null;
window.setTimeout = (fn, ms) => { if (ms === 5 * 60 * 1000) deadline = fn; return 0; };
window.clearTimeout = () => {};
window.requestAnimationFrame = () => 0;
window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const transcripts = [];
let holdTranscript = null;
let transcriptAnswer = { ok: true, status: 200, json: async () => ({ name: 'talk.transcript.txt', lines: 2 }) };

// The capture: two streams, and a recorder the test drives.
let refuseScreen = null, refuseMic = null, asked = [];
function track(kind) {
  const t = new window.EventTarget();
  return Object.assign(t, { kind, stopped: false, stop() { t.stopped = true; } });
}
let screenTrack, micTrack;
const media = {
  getDisplayMedia: async (o) => { asked.push(['screen', o]); if (refuseScreen) throw refuseScreen; screenTrack = track('video'); return { getTracks: () => [screenTrack] }; },
  getUserMedia: async (o) => { asked.push(['mic', o]); if (refuseMic) throw refuseMic; micTrack = track('audio'); return { getTracks: () => [micTrack], getAudioTracks: () => [micTrack] }; },
};
Object.defineProperty(window.navigator, 'mediaDevices', { configurable: true, value: media });
window.MediaStream = function (tracks) { this.tracks = tracks; };
let recorder = null;
window.MediaRecorder = class {
  constructor(stream, opts) { recorder = this; this.stream = stream; this.opts = opts; this.mimeType = opts.mimeType; this.state = 'inactive'; }
  start() { this.state = 'recording'; }
  data(n) { this.ondataavailable({ data: new window.Blob(['x'.repeat(n || 4)]) }); }
  stop() { this.state = 'inactive'; if (!this.empty) this.data(); this.onstop(); }
};
window.MediaRecorder.isTypeSupported = (t) => /^video\/mp4/.test(t);
// A <video> that loads and seeks, and a canvas that makes a JPEG. As in a
// browser, it loads only what crowd's Content-Security-Policy allows.
let videoPlays = true;
const policy = /^\s*"media-src ([^"]*)",$/m.exec(require('fs').readFileSync(
  require('path').join(__dirname, '../Sources/CrowDaemon/StaticAssets.swift'), 'utf8'))[1].split(' ');
const allowed = (url) => policy.includes(url.startsWith('blob:') ? 'blob:' : "'self'");
const HV = window.HTMLVideoElement.prototype;
Object.defineProperties(HV, {
  src: { configurable: true, set(url) { setImmediate(() => this.dispatchEvent(new window.Event(videoPlays && allowed(url) ? 'loadeddata' : 'error'))); } },
  currentTime: { configurable: true, set() { setImmediate(() => this.dispatchEvent(new window.Event('seeked'))); } },
  duration: { configurable: true, get: () => 12 }, videoWidth: { configurable: true, get: () => 3136 }, videoHeight: { configurable: true, get: () => 1960 },
});
window.HTMLMediaElement.prototype.load = () => {};
window.HTMLMediaElement.prototype.pause = () => {};
const drawn = [];
window.HTMLCanvasElement.prototype.getContext = () => ({ drawImage(v, x, y, w, h) { drawn.push([w, h]); } });
window.HTMLCanvasElement.prototype.toBlob = (done) => done(new window.Blob(['jpg'], { type: 'image/jpeg' }));
window.URL.createObjectURL = () => 'blob:x';
window.URL.revokeObjectURL = () => {};
let now = 1000000;
window.Date.now = () => now;

const uploads = [];
// As a real fetch: a request that hangs ends when its signal does.
function orAborted(wait, signal) {
  return Promise.race([wait, new Promise((_, reject) => {
    if (signal) signal.addEventListener('abort', () => reject(new Error('aborted')));
  })]);
}
let holdUpload = null;
let uploadStatus = 200;
window.fetch = async (url, opts) => {
  if (/\/transcript\?/.test(url)) {
    transcripts.push(url);
    if (holdTranscript) await orAborted(holdTranscript, opts.signal);
    return transcriptAnswer;
  }
  if (!String(url).startsWith('/artifacts/')) return { ok: true, status: 200, json: async () => ({}) };
  const original = decodeURIComponent(opts.headers['X-Filename']);
  uploads.push({ url, name: original });
  if (holdUpload && holdUpload.for.test(original)) await orAborted(holdUpload.until, opts.signal);
  if (uploadStatus !== 200) return { ok: false, status: uploadStatus };
  const name = 'drop-0a1b2c3d-' + original;
  return { ok: true, status: 200, json: async () => ({ name, path: '/t/' + name, url: url + '/' + name }) };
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
  'spawn-child': () => { if (refuse) throw refuse; return { session_id: 's-new', name: 'widgets-x', agent_started: true }; },
  'create-manager': () => ({ session_id: 'm-new', name: 'Manager 2', seeded: true }),
};
T.rpc = async (method, params) => {
  calls.push({ method, params: params || {} });
  return server[method] ? server[method](params || {}) : {};
};
const last = (method) => (calls.filter((c) => c.method === method).pop() || {}).params;

const doc = window.document;
const board = doc.getElementById('board');
const ta = () => board.querySelector('.qs-prompt');
const chips = () => Array.from(board.querySelectorAll('.nb-files .agent-attachment'));
const planText = () => board.querySelector('.nb-plan').textContent;
const file = (name, type) => new window.File(['data'], name, { type: type || 'image/png' });
function type(text) {
  ta().value = text;
  ta().dispatchEvent(new window.Event('input', { bubbles: true }));
}
function enter() { ta().dispatchEvent(new window.KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); }
function drag(kind, target, files, types) {
  const e = new window.Event(kind, { bubbles: true, cancelable: true });
  e.dataTransfer = { types: types || ['Files'], files, dropEffect: '' };
  target.dispatchEvent(e);
  return e;
}
async function drainAll() { for (let i = 0; i < 6; i++) await drain(); }
async function openNew() {
  doc.getElementById('sidebar').querySelector('.nav-plus').click();
  await drain();
}
const record = () => board.querySelector('.nb-record');
const bar = () => doc.querySelector('#record-bar');
const note = () => board.querySelector('.nb-video-note').textContent;
async function start() { record().click(); await drainAll(); }
const refusal = (name) => Object.assign(new Error('no'), { name });

(async () => {
  T.render([]);
  await openNew();

  console.log('Recording');
  check('the button is there', !record().hidden && !record().disabled);
  await start();
  check('it asks for the screen, then the microphone', asked.map((a) => a[0]).join() === 'screen,mic');
  check('one recorder gets both', recorder.stream.tracks.length === 2 && /^video\/mp4/.test(recorder.mimeType));
  check('a bar shows, and the chip', !!bar() && chips().length === 1 && /Recording/.test(chips()[0].textContent));
  type('Fix what I show');
  check('Start waits for it', board.querySelector('.qs-send').disabled && /^Recording your screen/.test(planText()));
  check('a second recording can\'t start, nor dictation', record().disabled && board.querySelector('.nb-mic').disabled);
  T.leave(); board.innerHTML = '';
  now += 65000; T.tick();
  check('the bar stays on other pages, with the time', /Recording 1:05 of 10:00/.test(bar().textContent));
  await openNew();
  let release;
  holdTranscript = new Promise((r) => { release = r; });
  bar().querySelector('.record-stop').click();
  await drainAll();
  check('Stop ends the capture and takes the bar away', !bar() && screenTrack.stopped && micTrack.stopped);
  check('it uploads as an MP4', uploads[0].name === 'screen-recording.mp4');
  check('Start waits for the transcript', board.querySelector('.qs-send').disabled && /Transcribing/.test(chips()[0].textContent));
  release(); holdTranscript = null;
  await drainAll();
  check('the chip shows its length, and nothing is missing', /1:05/.test(chips()[0].textContent) && note() === '');
  check('the transcript is asked for in the browser\'s language', /-screen-recording\.mp4\/transcript\?lang=en-US$/.test(transcripts[0]));
  check('stills are named by their time, and shrunk', uploads.slice(1).map((u) => u.name).join() === 'still-at-0m02s.jpg,still-at-0m06s.jpg,still-at-0m10s.jpg'
    && drawn[0].join() === '1568,980');
  chips()[0].querySelector('.nb-video-play').click();
  check('a press plays it', T.light.length === 1 && T.light[0][2] === 'video' && /screen-recording\.mp4$/.test(T.light[0][0]));
  enter();
  await drainAll();
  check('Start sends the video, its transcript, then its stills in order', last('spawn-child').attachments.names.join()
    === ['screen-recording.mp4', '', 'still-at-0m02s.jpg', 'still-at-0m06s.jpg', 'still-at-0m10s.jpg']
      .map((n) => n ? 'drop-0a1b2c3d-' + n : 'talk.transcript.txt').join());

  console.log('\nHow it ends');
  T.render([]);
  await openNew();
  await start();
  now += 11 * 60000; recorder.data();
  await drainAll();
  check('at the limit, by itself', !bar() && !T.recordOn() && /10:00/.test(chips()[0].textContent));
  await start();
  screenTrack.dispatchEvent(new window.Event('ended'));
  await drainAll();
  check('when sharing ends', !bar() && micTrack.stopped && chips().length === 2);
  const before = uploads.length;
  await start();
  chips()[2].querySelector('.agent-attachment-remove').click();
  await drainAll();
  check('× on its chip throws it away', !bar() && screenTrack.stopped && chips().length === 2 && uploads.length === before);
  await start();
  bar().querySelector('.record-discard').click();
  await drainAll();
  check('so does Discard', !bar() && chips().length === 2 && uploads.length === before);
  await start();
  T.draft.files = { draft: null, items: [] };
  T.tick();
  await drainAll();
  check('another start put in the box ends it, and it isn\'t kept', !T.recordOn() && screenTrack.stopped && uploads.length === before);
  T.rerender();
  await start();
  recorder.empty = true;
  bar().querySelector('.record-stop').click();
  await drainAll();
  check('one with no data says so', chips().length === 0 && /Nothing was recorded/.test(T.alerts.pop()));

  console.log('\nRefused');
  refuseScreen = refusal('NotAllowedError');
  await start();
  check('no screen: says how to allow it, and nothing records', !T.recordOn() && /Screen & System Audio Recording/.test(T.alerts.pop()));
  refuseScreen = null; refuseMic = refusal('NotAllowedError');
  await start();
  check('no microphone: the screen is let go', screenTrack.stopped && !bar() && /Microphone/.test(T.alerts.pop()) && !record().disabled);
  refuseMic = null;

  console.log('\nWhat is missing');
  transcriptAnswer = { ok: true, status: 200, json: async () => ({ name: null, reason: 'Nothing was said in it.' }) };
  videoPlays = false;
  drag('drop', board, [file('phone.mov', 'video/quicktime')]);
  await drainAll();
  check('a dropped video says what it lacks, and still goes', chips().length === 1
    && /No transcript\. Nothing was said in it\./.test(note()) && /No stills\./.test(note()));
  type('Look at this');
  enter();
  await drainAll();
  check('as its path', last('spawn-child').attachments.names.join() === 'drop-0a1b2c3d-phone.mov');
  T.render([]);
  await openNew();
  const never = new Promise(() => {});
  videoPlays = true;
  holdTranscript = never;
  drag('drop', board, [file('long.mp4', 'video/mp4')]);
  await drainAll();
  type('Look at this too');
  check('a transcript that hangs holds Start', board.querySelector('.qs-send').disabled && /Transcribing/.test(chips()[0].textContent));
  deadline();
  await drainAll();
  check('until the deadline: then it says so, and Start is free', !board.querySelector('.qs-send').disabled
    && /^No transcript\. crowd took too long\./.test(note()));
  enter();
  await drainAll();
  check('and the stills still go', last('spawn-child').attachments.names.join()
    === ['long.mp4', 'still-at-0m02s.jpg', 'still-at-0m06s.jpg', 'still-at-0m10s.jpg'].map((n) => 'drop-0a1b2c3d-' + n).join());
  holdTranscript = null;
  transcriptAnswer = { ok: true, status: 200, json: async () => ({ name: 'talk.transcript.txt', lines: 2 }) };
  holdUpload = { for: /^still-/, until: never };
  T.render([]);
  await openNew();
  drag('drop', board, [file('slow.mp4', 'video/mp4')]);
  await drainAll();
  type('And this');
  const waited = board.querySelector('.qs-send').disabled;
  deadline();
  await drainAll();
  check('nor do stills whose upload hangs', waited && !board.querySelector('.qs-send').disabled
    && note() === 'No stills. They couldn’t be uploaded.');
  enter();
  await drainAll();
  holdUpload = null;
  T.render([]);
  await openNew();
  uploadStatus = 413;
  T.yes = false;
  await start();
  bar().querySelector('.record-stop').click();
  await drainAll();
  check('a failed upload offers to save the only copy', chips().length === 0 && /over the 500 MB upload limit.*Save it/.test(T.asked.pop() || ''));

  T.rerender();
  T.draft.dictation = { state: 'listening' };
  T.rerender();
  check('nor a recording while you dictate', record().disabled);
  T.draft.dictation = null;

  console.log('\nPieces');
  check('the clock', T.clock(0) === '0:00' && T.clock(65.9) === '1:05' && T.clock(600) === '10:00');
  check('stills: at most twelve, inside the video', T.times(600).length === 12 && T.times(600)[11] < 600 && T.times(3).join() === '1.5' && T.times(NaN).join() === '0');
  delete media.getDisplayMedia;
  T.leave(); board.innerHTML = '';
  await openNew();
  check('no capture in this browser, no button', record().hidden);

  console.log(failed ? `\n${failed} FAILED` : '\nall ok');
  process.exit(failed ? 1 : 0);
})();
