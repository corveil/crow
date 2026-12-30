'use strict';
// Crow web UI — dictation into a message box: New's (crow#2068), a session's
// (agent-composer.js) and Chat's (chat.js).
//
// The microphone button records here. When you stop, the recording becomes
// 16 kHz samples and goes to crowd (`POST /dictation`), which transcribes it on
// its own machine and keeps nothing. The words land at the caret.
//
// While you talk, the samples also go to crowd as they come (`/dictation/live`),
// and the words it hears so far show under the text. That is only a preview:
// what lands in the text comes from the whole recording, so a browser or a
// connection that can't do it live loses nothing else.
//
// A draft `d` is what one box is for: `text`, `busy`, and `place`, where it is
// drawn:
//   shown()    its page is open
//   box()      the text box that holds its text, on screen or not, or null
//   focus()    puts the caret back in it
//   changed()  draws it again
//   slot()     what the box holds now, where that can change: { key, text }.
//              Without it the box always holds the draft
//   inline     it has no line of its own that says what is going on
// One draft listens at a time, and leaving its page stops it (`dictationLeave`).
// The words go where they were said for: a session's box turns from the message
// to a question's answer and back, on screen or after you left it.
// The draft holds one dictation at a time, `d.dictation`:
//   { state, message, blob, ... }
//   asking     the browser is asking for the microphone
//   listening  recording
//   writing    crowd is turning it into words
//   failed     `message` says why; `blob`, when there is one, can be tried again
// Sending waits for the first three. The recording is held in this
// page alone, until its words arrive or you discard it.

const DICTATION_MAX_MS = 5 * 60 * 1000;
const DICTATION_RATE = 16000;  // SpeechToText.sampleRate
// Long enough for five minutes of speech, or a model's first download.
const DICTATION_WAIT_MS = 3 * 60 * 1000;

// crowd's `GET /dictation`, or null until it answers. The button is hidden
// while there is none, and where that machine can't transcribe.
let dictationOffer = null;
// Every draft dictated into: for Esc, and so that only one listens.
const dictationDrafts = new Set();

function dictationURL() {
  return '/dictation?locale=' + encodeURIComponent(navigator.language || '');
}

// On every open of New, and of a session until it answers.
async function dictationCheck(changed) {
  try {
    const res = await fetch(dictationURL(), { credentials: 'same-origin' });
    if (!res.ok) return;
    const offer = await res.json();
    if (offer && typeof offer.available === 'boolean') dictationOffer = offer;
  } catch (_) { return; /* asked again at the next open */ }
  changed();
}

function dictationActive(d) {
  return !!d.dictation && d.dictation.state !== 'failed';
}

// What the box says while Start waits, or null.
function dictationPlan(d) {
  if (!dictationActive(d)) return null;
  const text = {
    asking: 'Waiting for the microphone. Allow it if the browser or macOS asks.',
    listening: 'Listening. Press the microphone or Esc when you’re done.',
    writing: dictationOffer && dictationOffer.needs_download
      ? 'Downloading the speech model for your language, then writing down what you said…'
      : 'Writing down what you said…',
  }[d.dictation.state];
  return { text, waiting: true };
}

function dictationRefusal(e) {
  const name = e && e.name;
  if (name === 'NotAllowedError' || name === 'SecurityError') {
    return inTauri()
      ? 'Crow isn’t allowed to use the microphone. Turn on Crow in System Settings → Privacy & Security → Microphone, then quit and reopen Crow.'
      : 'This page isn’t allowed to use the microphone. Allow it in the browser’s settings for this site. On a Mac, the browser must also be on in System Settings → Privacy & Security → Microphone.';
  }
  if (name === 'NotFoundError') return 'No microphone was found.';
  return 'The microphone couldn’t be opened' + (e && e.message ? ': ' + e.message : '') + '.';
}

function dictationFail(d, message, blob) {
  const { slot = null, caret = null } = d.dictation || {};
  d.dictation = { state: 'failed', message, blob: blob || null, slot, caret };
  d.place.changed();
}

// Lets go of the microphone for the drafts `which` picks. What they heard is
// still written down, each into its own draft; words already on their way stay so.
function dictationHush(which) {
  for (const d of dictationDrafts) {
    if (!dictationActive(d) || !which(d)) continue;
    const run = d.dictation;
    dictationMark(d);
    if (run.state !== 'writing') dictationStop(d);
  }
}

// Called by everything that changes what is on screen, once that is decided and
// before a box is emptied or given another session's text: the caret is in it.
function dictationLeave() {
  dictationHush((d) => !d.place.shown());
}

async function dictationStart(d) {
  // One of them has the microphone at a time: a recording, or one draft.
  if (d.busy || newBoxRecordOn() || dictationActive(d) || (d.dictation && d.dictation.blob)) return;
  dictationHush((other) => other !== d);
  if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia || typeof MediaRecorder === 'undefined') {
    dictationFail(d, window.isSecureContext === false
      ? 'The browser gives no microphone to a page opened over plain http. Open Crow on localhost or over https to dictate.'
      : 'This browser can’t record from a microphone.', null);
    return;
  }
  dictationDrafts.add(d);
  const run = { state: 'asking', message: '', blob: null, stream: null, recorder: null, timer: null, abort: null, caret: null, slot: dictationSlot(d), live: null, heard: '' };
  d.dictation = run;
  dictationMark(d);
  d.place.changed();
  try {
    run.stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    // Stopped while the browser was asking.
    if (d.dictation !== run) { dictationRelease(run); return; }
    const chunks = [];
    const recorder = run.recorder = new MediaRecorder(run.stream);
    recorder.ondataavailable = (e) => { if (e.data && e.data.size) chunks.push(e.data); };
    // Also when the microphone is unplugged: what it heard still counts.
    recorder.onstop = () => {
      dictationRelease(run);
      if (d.dictation !== run) return;
      run.blob = new Blob(chunks, { type: recorder.mimeType || '' });
      dictationWrite(d, run);
    };
    recorder.start();
  } catch (e) {
    dictationRelease(run);
    if (d.dictation === run) dictationFail(d, dictationRefusal(e), null);
    return;
  }
  run.state = 'listening';
  run.started = Date.now();
  run.timer = setInterval(() => {
    dictationMark(d);
    // The microphone never stays on behind another page, however you left.
    if (!d.place.shown() || Date.now() - run.started >= DICTATION_MAX_MS) dictationStop(d);
    else d.place.changed();
  }, 1000);
  d.place.changed();
  dictationLive(d, run);
}

// The words so far, in `run.heard`. Every failure in here is silent.
async function dictationLive(d, run) {
  // The first use of a language downloads its model; that waits for the stop.
  if (typeof AudioWorkletNode === 'undefined' || (dictationOffer && dictationOffer.needs_download)) return;
  const live = run.live = { context: null, socket: null };
  try {
    const context = live.context = new AudioContext();
    await context.audioWorklet.addModule('/dictation-worklet.js');
    // Stopped while it loaded.
    if (run.live !== live) return;
    const socket = live.socket = new WebSocket(wsURL('/dictation/live?locale=' + encodeURIComponent(navigator.language || '')));
    // What is said before the socket opens.
    let early = [];
    socket.onopen = () => { for (const samples of early) socket.send(samples); early = null; };
    socket.onmessage = (e) => {
      if (run.live !== live) return;
      let text;
      try { text = JSON.parse(e.data).text; } catch (_) { return; }
      if (typeof text !== 'string' || text === run.heard) return;
      run.heard = text;
      if (d.dictation === run) d.place.changed();
    };
    // Hung up by crowd: words that no longer follow you would mislead.
    socket.onclose = () => {
      if (run.live !== live) return;
      dictationLiveEnd(run);
      run.heard = '';
      if (d.dictation === run) d.place.changed();
    };
    const node = new AudioWorkletNode(context, 'dictation-samples');
    node.port.onmessage = (e) => {
      if (early) early.push(e.data);
      else if (socket.readyState === 1) socket.send(e.data);
    };
    context.createMediaStreamSource(run.stream).connect(node);
    // Browsers run only what leads to the output. The node plays nothing.
    node.connect(context.destination);
    if (context.state === 'suspended') await context.resume();
  } catch (_) {
    if (run.live === live) dictationLiveEnd(run);
  }
}

function dictationLiveEnd(run) {
  const live = run.live;
  run.live = null;
  if (!live) return;
  if (live.socket) live.socket.close();
  if (live.context) live.context.close().catch(() => {});
}

// The button or Esc: stop asking, stop listening, or stop waiting for crowd.
function dictationStop(d) {
  const run = d.dictation;
  if (!dictationActive(d)) return;
  if (run.state === 'asking') {
    d.dictation = null;
  } else if (run.state === 'listening') {
    run.state = 'writing';
    dictationMark(d);
    clearInterval(run.timer);
    if (run.recorder.state !== 'inactive') run.recorder.stop();
    // Now, not once the recorder has handed over what it heard.
    dictationRelease(run);
  } else if (run.abort) {
    run.abort.abort();
  }
  d.place.changed();
}

// The text it was for is being replaced: let go of the microphone and the words.
function dictationDrop(d) {
  const run = d.dictation;
  d.dictation = null;
  if (!run) return;
  if (run.abort) run.abort.abort();
  dictationRelease(run);
}

function dictationRelease(run) {
  clearInterval(run.timer);
  dictationLiveEnd(run);
  if (run.stream) for (const track of run.stream.getTracks()) track.stop();
}

async function dictationWrite(d, run) {
  run.state = 'writing';
  run.abort = new AbortController();
  const timer = setTimeout(() => { run.late = true; run.abort.abort(); }, DICTATION_WAIT_MS);
  d.place.changed();
  let text = '';
  let failure = '';
  try {
    const samples = run.blob.size ? await dictationSamples(run.blob) : null;
    if (samples && samples.length) {
      const res = await fetch(dictationURL(), {
        method: 'POST',
        headers: { 'Content-Type': 'application/octet-stream' },
        body: samples,
        credentials: 'same-origin',
        signal: run.abort.signal,
      });
      const answer = await res.json().catch(() => ({}));
      if (!res.ok || typeof answer.text !== 'string') {
        throw new Error(answer.error || (res.status === 401 || res.status === 403 ? 'sign in again' : 'HTTP ' + res.status));
      }
      text = answer.text.trim();
    }
  } catch (e) {
    failure = run.late ? 'crowd took too long. If it is downloading a speech model, that goes on without this page'
      : run.abort.signal.aborted ? 'you stopped it' : (e && e.message) || String(e);
  }
  clearTimeout(timer);
  if (d.dictation !== run) return;
  if (failure) {
    dictationFail(d, 'What you said wasn’t written down: ' + failure + '.', run.blob);
    return;
  }
  if (dictationOffer) dictationOffer.needs_download = false;
  if (!text) {
    dictationFail(d, 'No words were heard. Check which microphone is in use, and try again.', null);
    return;
  }
  d.dictation = null;
  dictationInsert(d, run, text);
  d.place.changed();
}

// The recording as crowd takes it: mono 16-bit samples. An audio context at
// that rate decodes whatever format this browser records, and resamples it.
async function dictationSamples(blob) {
  const context = new OfflineAudioContext(1, 1, DICTATION_RATE);
  const audio = await context.decodeAudioData(await blob.arrayBuffer());
  const channels = [];
  for (let c = 0; c < audio.numberOfChannels; c++) channels.push(audio.getChannelData(c));
  const out = new Int16Array(audio.length);
  for (let i = 0; i < out.length; i++) {
    let sum = 0;
    for (const channel of channels) sum += channel[i];
    out[i] = Math.max(-1, Math.min(1, sum / channels.length)) * 32767;
  }
  return out;
}

function dictationSlot(d) {
  return d.place.slot ? d.place.slot() : null;
}

// The box, while it holds what this dictation is for.
function dictationBox(d, run) {
  const now = dictationSlot(d);
  return (now && now.key) === (run.slot && run.slot.key) ? d.place.box() : null;
}

// Keeps where the words go: the caret, or the end of a selection, so they never
// replace it. It stands in once the box holds something else, so whatever
// changes what the box holds calls this first.
function dictationMark(d) {
  const run = d.dictation;
  const ta = run && dictationBox(d, run);
  if (ta) run.caret = ta.selectionEnd;
}

function dictationInsert(d, run, words) {
  const ta = dictationBox(d, run);
  const held = run.slot || d;
  const caret = run.caret;
  const text = ta ? ta.value : held.text;
  const at = Math.min(ta ? ta.selectionEnd : caret == null ? text.length : caret, text.length);
  const before = text.slice(0, at);
  const after = text.slice(at);
  // Chinese and Japanese put no space between words.
  const spaced = !/[\u3040-\u30ff\u3400-\u9fff]/.test(words);
  const lead = spaced && before && !/[\s(\[{"'“‘]$/.test(before) ? ' ' : '';
  const tail = spaced && after && !/^[\s.,;:!?)\]}"'”’]/.test(after) ? ' ' : '';
  const next = before + lead + words + tail + after;
  if (!ta) { held.text = next; return; }
  ta.value = next;
  const end = at + lead.length + words.length;
  ta.setSelectionRange(end, end);
  // The box's own listeners keep the draft and size it, as for typed text.
  ta.dispatchEvent(new Event('input', { bubbles: true }));
  // Ready to edit, unless you are doing something else by now.
  const focused = document.activeElement;
  if (!focused || focused === document.body || focused.classList.contains('nb-mic')) d.place.focus();
}

// ---------------------------------------------------------------------------
// The button and its note
// ---------------------------------------------------------------------------

// `draft()` is the one the box shows now: a session's box is every session's.
function dictationControl(draft) {
  const button = composerTool('nb-mic', 'mic', 'Dictate');
  button.hidden = true;
  const time = el('span', 'nb-mic-time');
  time.setAttribute('aria-hidden', 'true');
  button.appendChild(time);
  button.onclick = () => {
    const d = draft();
    if (d) (dictationActive(d) ? dictationStop : dictationStart)(d);
  };
  return button;
}

// The words heard so far, under the text they will go into. Not a live region:
// a screen reader would talk over whoever is dictating.
function dictationHeard() {
  const heard = el('div', 'nb-mic-heard');
  heard.hidden = true;
  return heard;
}

// Why it failed, with what can be done about it.
function dictationNote() {
  const note = el('div', 'nb-mic-note');
  note.setAttribute('role', 'alert');
  note.hidden = true;
  return note;
}

function dictationRender(card, d) {
  const run = d.dictation;
  const state = run ? run.state : '';
  const button = card.querySelector('.nb-mic');
  if (!button) return;  // the box isn't drawn
  const listening = state === 'listening';
  button.hidden = !(dictationOffer && dictationOffer.available) && !run;
  button.disabled = !!d.busy || !!(run && run.blob && state === 'failed')
    // One of them has the microphone at a time.
    || newBoxRecordOn();
  button.classList.toggle('nb-mic-on', listening);
  button.setAttribute('aria-pressed', String(listening));
  const label = listening ? 'Stop dictation' : dictationActive(d) ? 'Cancel dictation' : 'Dictate';
  button.setAttribute('aria-label', label);
  button.title = listening ? 'Stop, and write down what you said (Esc)'
    : dictationActive(d) ? 'Stop waiting (Esc)'
      : 'Dictate. The machine crowd runs on turns your speech into text, and keeps no audio.';
  const seconds = listening ? Math.floor((Date.now() - run.started) / 1000) : 0;
  const time = listening ? Math.floor(seconds / 60) + ':' + String(seconds % 60).padStart(2, '0')
    : !d.place.inline ? '' : state === 'asking' ? 'Allow the microphone…' : state === 'writing' ? 'Writing…' : '';
  const timeEl = button.querySelector('.nb-mic-time');
  if (timeEl.textContent !== time) timeEl.textContent = time;

  const heard = card.querySelector('.nb-mic-heard');
  const words = dictationActive(d) ? run.heard || '' : '';
  heard.hidden = !words;
  if (heard.textContent !== words) {
    heard.textContent = words;
    // The newest words stay in view.
    heard.scrollTop = heard.scrollHeight;
  }

  const note = card.querySelector('.nb-mic-note');
  const failed = state === 'failed' ? run : null;
  if (note.__run === failed) return;
  note.__run = failed;
  note.replaceChildren();
  note.hidden = !failed;
  if (!failed) return;
  note.appendChild(el('span', null, failed.message));
  const action = (text, act) => {
    const b = el('button', 'text-prompt-btn', text);
    b.type = 'button';
    b.onclick = () => { act(); d.place.focus(); };
    note.appendChild(b);
  };
  if (failed.blob) {
    action('Try again', () => {
      const retry = { state: 'writing', message: '', blob: failed.blob, stream: null, timer: null, caret: failed.caret, slot: failed.slot };
      d.dictation = retry;
      dictationWrite(d, retry);
    });
  }
  action(failed.blob ? 'Discard the recording' : 'Dismiss', () => { d.dictation = null; d.place.changed(); });
}

// Esc stops it wherever the focus is on its page. A dialog over it keeps its own Esc.
document.addEventListener('keydown', (e) => {
  if (e.key !== 'Escape' || e.isComposing) return;
  const d = [...dictationDrafts].find((x) => dictationActive(x) && x.place.shown());
  if (!d || modalDialogOpen()) return;
  e.preventDefault();
  e.stopPropagation();
  dictationStop(d);
}, true);
