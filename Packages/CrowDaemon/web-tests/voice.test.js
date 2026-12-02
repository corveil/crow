// Spoken notifications (voice spike): drives the real emitEvent path in
// notifications.js against a fake speechSynthesis, and checks gating, template
// rendering, voice-replaces-chime, chime-before-voice, dedup and burst coalescing,
// and that chat speech (Listen / Auto-read / Follow) reads in the same voice.
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');

const epilogue = `
;globalThis.__t = {
  setSessions(list) { sessions = list; },
  setSelected(id) { selectedId = id; },
  setNotifications(raw) { uiConfig.notifications = parseNotificationSettings(raw); },
  emit(ev, key, detail) { emitEvent(ev, key, detail); },
  flush() { flushVoiceQueue(); },
  render(tpl, ev, key, detail) { return renderVoiceTemplate(tpl, voiceContext(ev, key, detail)); },
  spyChime(fn) { crowSound.play = fn; },
  setDefaults(events) { setVoiceDefaults(events); },
  // Chat speech (#1549): Listen, Auto-read and Follow all speak through startChatSpeech.
  chatListenButton, stopChatSpeech, setChatAutoRead, queueChatAutoRead,
  set chatSpeechUnlocked(v) { chatSpeechUnlocked = v; },
  get chatSpeech() { return chatSpeech; },
};
`;

function load() {
  const dom = new JSDOM('<!doctype html><html><body></body></html>',
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  const spoken = [];
  window.SpeechSynthesisUtterance = function (text) { this.text = text; };
  const synth = window.speechSynthesis = {
    paused: false,
    getVoices() {
      return [{ name: 'Samantha', lang: 'en-US', default: true }, { name: 'Fred', lang: 'en-US' }];
    },
    addEventListener() {},
    speak(u) { spoken.push(u); if (u.onend) u.onend(); },
    cancel() {},
    resume() {},
  };
  window.WebSocket = function () {
    return { send() {}, close() {},
      set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 1; // timers never fire; the test flushes the voice queue itself
  window.requestAnimationFrame = () => 0;
  window.document.hasFocus = () => true;
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  window.localStorage.clear();
  const ctx = dom.getInternalVMContext();
  try {
    vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' });
  } catch (e) {
    console.log('[load warn]', e.message);
  }
  const T = ctx.__t;
  if (!T) throw new Error('epilogue did not run');
  const chimes = [];
  T.spyChime((name) => chimes.push(name));
  T.setSessions([
    { id: 's1', name: 'crow-1078-fix-tab', repo: 'crow' },
    { id: 's2', name: 'api-12', repo: 'acme-api' },
    { id: 's3', name: 'web-3', repo: 'acme-web' },
  ]);
  T.setSelected('none');
  return { T, spoken, chimes, synth };
}

let pass = 0;
let fail = 0;
const check = (name, cond, extra) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name + (extra !== undefined ? ' — got ' + JSON.stringify(extra) : '')); }
};

console.log('voice: off by default');
{
  const { T, spoken, chimes } = load();
  T.setNotifications({});
  T.emit('agentWaiting', 's1');
  T.flush();
  check('nothing spoken when voiceEnabled is absent', spoken.length === 0, spoken.map((u) => u.text));
  check('the chime still plays', chimes.length === 1, chimes);
}

console.log('voice: speaks the default template and replaces the chime');
{
  const { T, spoken, chimes } = load();
  T.setNotifications({ voiceEnabled: true, voiceName: 'Fred', voiceRate: 1.5, voiceVolume: 0.4 });
  T.emit('agentWaiting', 's1');
  T.flush();
  check('one utterance', spoken.length === 1, spoken.length);
  check('session slug read as words', spoken[0] && spoken[0].text === 'crow 1078 fix tab needs you', spoken[0] && spoken[0].text);
  check('configured voice picked', spoken[0] && spoken[0].voice && spoken[0].voice.name === 'Fred');
  check('rate and volume applied', spoken[0] && spoken[0].rate === 1.5 && spoken[0].volume === 0.4);
  check('chime suppressed (voice replaces it)', chimes.length === 0, chimes);
}

console.log('voice: chimeBeforeVoice keeps the chime');
{
  const { T, spoken, chimes } = load();
  T.setNotifications({ voiceEnabled: true, chimeBeforeVoice: true });
  T.emit('taskComplete', 's2');
  T.flush();
  check('chime played', chimes.length === 1, chimes);
  check('then spoken', spoken.length === 1 && spoken[0].text === 'api 12 is done', spoken.map((u) => u.text));
}

console.log('voice: per-event override and gating');
{
  const { T, spoken, chimes } = load();
  T.setNotifications({
    voiceEnabled: true,
    eventSettings: [
      'taskComplete', { soundName: 'Glass', voiceEnabled: false },
      'checksFailing', { soundName: 'Sosumi', voiceTemplate: 'Build broke on {repo}, PR {pr}' },
    ],
  });
  T.emit('taskComplete', 's1');
  T.emit('checksFailing', 's3', { title: '', body: 'PR #42 failing' });
  T.emit('configReloaded', 'config'); // default voice-off event
  T.flush();
  check('per-event voiceEnabled:false silences speech', !spoken.some((u) => /done/.test(u.text)));
  check('custom template rendered', spoken.length === 1 && spoken[0].text === 'Build broke on acme web, PR 42', spoken.map((u) => u.text));
  check('voice-off events still chime', chimes.length === 2, chimes);
}

console.log('voice: globalMute and focus rule');
{
  const { T, spoken } = load();
  T.setNotifications({ voiceEnabled: true, globalMute: true });
  T.emit('agentWaiting', 's1');
  T.flush();
  check('globalMute silences voice', spoken.length === 0);
  T.setNotifications({ voiceEnabled: true });
  T.setSelected('s1');
  T.emit('agentWaiting', 's1');
  T.flush();
  check('focused+selected session is not announced', spoken.length === 0, spoken.map((u) => u.text));
}

console.log('voice: dedup and burst coalescing');
{
  const { T, spoken } = load();
  T.setNotifications({ voiceEnabled: true });
  T.emit('taskComplete', 's1');
  T.emit('taskComplete', 's1'); // within 2s — deduped
  T.flush();
  check('2s dedup per (key,event)', spoken.length === 1, spoken.map((u) => u.text));
  spoken.length = 0;
  T.emit('agentWaiting', 's1');
  T.emit('agentWaiting', 's2');
  T.emit('agentWaiting', 's3');
  T.flush();
  check('3+ of one event become a count', spoken.length === 1 && spoken[0].text === '3 sessions need you', spoken.map((u) => u.text));
}

console.log('voice: daemon-supplied defaults win');
{
  const { T, spoken } = load();
  T.setDefaults({ taskComplete: { default_voice_enabled: true, default_voice_template: '{session} finished' } });
  T.setNotifications({ voiceEnabled: true });
  T.emit('taskComplete', 's2');
  T.flush();
  check('server default template used', spoken[0] && spoken[0].text === 'api 12 finished', spoken.map((u) => u.text));
  check('automation title is spoken readably',
    T.render('{title}', 'autoWorkspaceCreated', 'https://x/1', { title: 'Auto-creating workspace — corveil/crow', body: '#1: x' })
      === 'Auto creating workspace, corveil crow');
}

console.log('voice: a refused utterance falls back to the chime');
{
  const { T, spoken, chimes, synth } = load();
  synth.speak = (u) => { spoken.push(u); if (u.onerror) u.onerror({ error: 'not-allowed' }); };
  T.setNotifications({ voiceEnabled: true });
  T.emit('agentWaiting', 's1');
  T.flush();
  check('chime played instead of silence', chimes.length === 1 && chimes[0] === 'Funk', chimes);
  T.emit('taskComplete', 's2');
  T.flush();
  check('while blocked, later events chime without trying to speak', spoken.length === 1 && chimes.length === 2, { spoken: spoken.length, chimes });
}

console.log('voice: a line refused by the backlog cap still chimes');
{
  const { T, spoken, chimes, synth } = load();
  synth.speak = (u) => { spoken.push(u); }; // never ends — utterances stay in flight
  T.setNotifications({ voiceEnabled: true });
  // Five different voice-on events in one flush = five lines; the cap is four.
  T.emit('agentWaiting', 's1');
  T.emit('taskComplete', 's2');
  T.emit('changesRequested', 's3');
  T.emit('checksFailing', 's1');
  T.emit('reviewRequested', 'r1');
  T.flush();
  check('four lines spoken', spoken.length === 4, spoken.map((u) => u.text));
  check('the refused fifth event chimes instead of going silent',
    chimes.length === 1 && chimes[0] === 'Glass', chimes);
}

// Settings: the voice list arrives late (voiceschanged). The one-shot repaint
// must not resurrect a Settings modal the user already closed (review of #1473).
async function settingsVoicesScenario() {
  console.log('voice: late voice list does not reopen a closed Settings');
  const { loadSettingsSource } = require('./load-client');
  const dom = new JSDOM(`<!doctype html><html><body><div id="app"><aside id="sidebar"></aside>
    <main id="detail"><header id="detail-header"></header><div id="tabbar"></div>
    <div id="board"></div><div id="detail-empty"><div class="empty-msg"></div></div></main></div></body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  let voices = [];
  const changed = [];
  window.SpeechSynthesisUtterance = function (t) { this.text = t; };
  window.speechSynthesis = {
    getVoices: () => voices,
    addEventListener(type, fn) { if (type === 'voiceschanged') changed.push(fn); },
    speak() {}, cancel() {}, resume() {},
  };
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  window.fetch = () => Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  const ctx = dom.getInternalVMContext();
  try {
    vm.runInContext(loadClientSource() + ';globalThis.__s={setRpc(f){rpc=f;}};' + loadSettingsSource(), ctx);
  } catch (e) { console.log('[load warn]', e.message); }
  ctx.__s.setRpc((m) => (m === 'get-config'
    ? Promise.resolve({ config: JSON.stringify({ notifications: { voiceEnabled: true } }), dev_root: '/d' })
    : m === 'list-agents' ? Promise.resolve({ agents: [] })
      : m === 'notifications-get' ? Promise.resolve({ notifications: { available_sounds: ['Glass'], custom_sounds: [] } })
        : Promise.reject(new Error('not stubbed: ' + m))));
  const drain = async () => { for (let i = 0; i < 100; i++) await Promise.resolve(); };
  const fireVoices = () => {
    voices = [{ name: 'Samantha', lang: 'en-US', default: true }];
    for (const fn of changed) fn();
  };
  const voiceOptions = () => [...window.document.querySelectorAll('option')].filter((o) => o.value === 'Samantha').length;

  await window.openSettings('notifications');
  await drain();
  check('Settings opened with an empty voice list', window.settingsIsOpen() && voiceOptions() === 0);
  await window.closeSettings(true);
  check('Settings closed', !window.settingsIsOpen());
  fireVoices();
  await drain();
  check('voiceschanged after close leaves Settings closed', !window.settingsIsOpen());

  await window.openSettings('notifications');
  await drain();
  check('reopening shows the voices that arrived meanwhile', window.settingsIsOpen() && voiceOptions() === 1);
  voices = voices.concat([{ name: 'Fred', lang: 'en-US' }]);
  for (const fn of changed) fn();
  await drain();
  check('a later voice-list change repaints the open modal',
    [...window.document.querySelectorAll('option')].some((o) => o.value === 'Fred'));
}

// Chat speech (#1549): Listen / Auto-read / Follow read replies with the voice,
// rate and volume from Settings → Notifications, resolved as each reply starts.
// A fake speechSynthesis with a real queue: speak() queues, cancel() errors
// what's queued ('canceled'), endAll() plays the queue through.
function loadChat(initialVoices) {
  const dom = new JSDOM('<!doctype html><html><body></body></html>',
    { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' });
  const { window } = dom;
  const state = { voices: initialVoices || [], changed: [] };
  window.SpeechSynthesisUtterance = function (text) { this.text = text; };
  const synth = window.speechSynthesis = {
    paused: false, queue: [], spoken: [], cancels: 0,
    getVoices: () => state.voices,
    addEventListener(type, fn) { if (type === 'voiceschanged') state.changed.push(fn); },
    speak(u) { this.queue.push(u); this.spoken.push(u); },
    cancel() { this.cancels++; for (const u of this.queue.splice(0)) if (u.onerror) u.onerror({ error: 'canceled' }); },
    resume() {},
    endAll() { for (const u of this.queue.splice(0)) if (u.onend) u.onend({}); },
  };
  window.WebSocket = function () {
    return { send() {}, close() {},
      set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 1;
  window.requestAnimationFrame = () => 0;
  window.document.hasFocus = () => true;
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');
  window.localStorage.clear();
  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) throw new Error('epilogue did not run');
  T.spyChime(() => {});
  T.setSessions([{ id: 's1', name: 'crow-1078-fix-tab', repo: 'crow' }]);
  T.setSelected('none');
  // One assistant bubble, shaped like chat.js renders it; `text` is its body.
  const bubble = (text) => {
    const msg = window.document.createElement('div');
    msg.className = 'chat-msg chat-assistant';
    const body = window.document.createElement('div');
    body.className = 'chat-msg-body';
    for (const para of [].concat(text)) {
      const p = window.document.createElement('p');
      p.textContent = para;
      body.appendChild(p);
    }
    msg.appendChild(body);
    const btn = T.chatListenButton(body);
    msg.appendChild(btn);
    window.document.body.appendChild(msg);
    return { msg, body, btn };
  };
  const fireVoices = (list) => { state.voices = list; for (const fn of state.changed) fn(); };
  return { T, synth, state, bubble, fireVoices, window };
}

const VOICES = [
  { name: 'Samantha', lang: 'en-US', default: true },
  { name: 'Daniel', lang: 'en-GB' },
];
const LONG = Array.from({ length: 12 }, (_, i) => 'This is sentence ' + (i + 1) + ' of a long reply, with a few words.').join(' ');

console.log('chat speech: Listen reads with the notification voice, rate and volume');
{
  const { T, synth, bubble } = loadChat(VOICES);
  T.setNotifications({ voiceName: 'Daniel', voiceRate: 1.3, voiceVolume: 0.5 });
  const b = bubble([LONG, 'Short.']);
  b.btn.click();
  const us = synth.spoken;
  check('a long reply is still queued as several chunks of ≤ 200 characters',
    us.length >= 3 && us.every((u) => u.text.length <= 200), us.map((u) => u.text.length));
  check('every chunk has the picked voice and its lang',
    us.every((u) => u.voice && u.voice.name === 'Daniel' && u.lang === 'en-GB'), us.map((u) => u.voice && u.voice.name));
  check('every chunk has the configured rate and volume',
    us.every((u) => u.rate === 1.3 && u.volume === 0.5), us.map((u) => [u.rate, u.volume]));
  check('the chip reads Stop while it plays', b.btn.classList.contains('speaking'));
  synth.endAll();
  check('the reply ends normally', !b.btn.classList.contains('speaking') && !T.chatSpeech);
  check('voice speech does not need voiceEnabled (notifications stay off)', us.length > 0);
}

console.log('chat speech: a name matching case-insensitively is picked, like notifications');
{
  const { synth, T, bubble } = loadChat(VOICES);
  T.setNotifications({ voiceName: 'daniel' });
  bubble('Hello.').btn.click();
  check('case-insensitive match', synth.spoken[0].voice && synth.spoken[0].voice.name === 'Daniel');
}

console.log('chat speech: no voice picked, or one this device lacks, keeps the system default');
for (const [label, raw] of [
  ['unset', { voiceRate: 0.8, voiceVolume: 0.6 }],
  ['empty', { voiceName: '', voiceRate: 0.8, voiceVolume: 0.6 }],
  ['unknown', { voiceName: 'Nobody Here', voiceRate: 0.8, voiceVolume: 0.6 }],
]) {
  const { T, synth, bubble } = loadChat(VOICES);
  T.setNotifications(raw);
  bubble([LONG]).btn.click();
  const us = synth.spoken;
  check(label + ': no chunk has a voice or lang set',
    us.length > 1 && us.every((u) => !('voice' in u) && !('lang' in u)), us.map((u) => u.voice));
  check(label + ': rate and volume still apply',
    us.every((u) => u.rate === 0.8 && u.volume === 0.6), us.map((u) => [u.rate, u.volume]));
}

console.log('chat speech: missing or out-of-range rate and volume');
{
  const { T, synth, bubble } = loadChat(VOICES);
  T.setNotifications({ voiceName: 'Samantha', voiceRate: 9, voiceVolume: -1 });
  bubble('Clamped.').btn.click();
  check('rate clamps to 2 and volume to 0', synth.spoken[0].rate === 2 && synth.spoken[0].volume === 0,
    [synth.spoken[0].rate, synth.spoken[0].volume]);
  T.stopChatSpeech();
  T.setNotifications({ voiceName: 'Samantha', voiceRate: 'fast' });
  bubble('Defaults.').btn.click();
  const u = synth.spoken[synth.spoken.length - 1];
  check('a non-number rate and a missing volume mean 1 and 1', u.rate === 1 && u.volume === 1, [u.rate, u.volume]);
}

console.log('chat speech: no settings loaded yet');
{
  const { synth, bubble } = loadChat(VOICES);
  bubble('Before config.').btn.click();
  const u = synth.spoken[0];
  check('speaks with the default voice at rate 1, volume 1', u && !('voice' in u) && u.rate === 1 && u.volume === 1);
}

console.log('chat speech: a voice list that arrives after page load is used');
{
  const { T, synth, bubble, fireVoices } = loadChat([]);
  T.setNotifications({ voiceName: 'Daniel' });
  const first = bubble('Too early.');
  first.btn.click();
  check('before the list loads: no voice (system default)', !('voice' in synth.spoken[0]));
  synth.endAll();
  fireVoices(VOICES);
  const second = bubble('After voiceschanged.');
  second.btn.click();
  const u = synth.spoken[synth.spoken.length - 1];
  check('after voiceschanged: the next reply uses the picked voice', u.voice && u.voice.name === 'Daniel' && u.lang === 'en-GB');
  synth.endAll();
  // Some browsers fill getVoices() without ever firing voiceschanged.
  const quiet = loadChat([]);
  quiet.T.setNotifications({ voiceName: 'Daniel' });
  quiet.state.voices = VOICES; // no event
  quiet.bubble('No event.').btn.click();
  const q = quiet.synth.spoken[0];
  check('a list filled without voiceschanged is still found when the reply starts',
    q.voice && q.voice.name === 'Daniel');
}

console.log('chat speech: a settings change applies from the next reply, no reload');
{
  const { T, synth, bubble } = loadChat(VOICES);
  T.setNotifications({ voiceName: 'Daniel', voiceRate: 1.3 });
  bubble('First.').btn.click();
  synth.endAll();
  T.setNotifications({ voiceName: 'Samantha', voiceRate: 0.7 });
  bubble('Second.').btn.click();
  const [a, b] = synth.spoken;
  check('first reply: Daniel at 1.3', a.voice.name === 'Daniel' && a.rate === 1.3);
  check('second reply: Samantha at 0.7', b.voice.name === 'Samantha' && b.rate === 0.7);
  synth.endAll();
  T.setNotifications({});
  bubble('Third.').btn.click();
  const c = synth.spoken[2];
  check('clearing the voice goes back to the system default', !('voice' in c) && c.rate === 1);
}

console.log('chat speech: Auto-read (and Follow, which plays through it) uses the voice too');
{
  const { T, synth, bubble } = loadChat(VOICES);
  T.setNotifications({ voiceName: 'Daniel', voiceRate: 1.2, voiceVolume: 0.9 });
  T.chatSpeechUnlocked = true;
  T.setChatAutoRead(true);
  const a = bubble('First auto reply.');
  const b = bubble([LONG]);
  T.queueChatAutoRead(a.msg);
  T.queueChatAutoRead(b.msg);
  check('the first reply plays, the second waits', synth.queue.length === 1 && a.btn.classList.contains('speaking'));
  synth.endAll();
  check('the second starts when the first ends', b.btn.classList.contains('speaking') && synth.queue.length > 1);
  check('every auto-read chunk has the voice, rate and volume',
    synth.spoken.every((u) => u.voice && u.voice.name === 'Daniel' && u.rate === 1.2 && u.volume === 0.9));
  synth.endAll();
  T.setChatAutoRead(false);
}

console.log('chat speech: the shared queue with notifications is unchanged');
{
  const { T, synth, bubble } = loadChat(VOICES);
  T.setNotifications({ voiceEnabled: true, voiceName: 'Daniel', voiceRate: 1.1 });
  const b = bubble([LONG]);
  b.btn.click();
  const n = synth.queue.length;
  T.emit('agentWaiting', 's1');
  T.flush();
  check('a notification line queues behind the reply (no cancel)',
    synth.cancels === 0 && synth.queue.length === n + 1
    && synth.queue[n].text === 'crow 1078 fix tab needs you' && b.btn.classList.contains('speaking'));
  check('…in the same voice and rate as the reply',
    synth.queue[n].voice.name === 'Daniel' && synth.queue[0].voice.name === 'Daniel'
    && synth.queue[n].rate === 1.1 && synth.queue[0].rate === 1.1);
  synth.endAll();
  check('the reply ends, then the notification is spoken', !b.btn.classList.contains('speaking')
    && synth.spoken[synth.spoken.length - 1].text === 'crow 1078 fix tab needs you');
  b.btn.click();
  T.emit('taskComplete', 's1');
  T.flush();
  b.btn.click(); // Stop
  check('Stop cancels the reply and the notification queued behind it',
    synth.cancels === 1 && synth.queue.length === 0 && !b.btn.classList.contains('speaking'));
}

settingsVoicesScenario().catch((e) => { fail++; console.log('  ✗ settings scenario threw', e); }).then(() => {
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
});
