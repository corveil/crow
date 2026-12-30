'use strict';
// Crow web UI — dictation into New (crow#2068).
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
// The draft holds one dictation at a time, `d.dictation`:
//   { state, message, blob, ... }
//   asking     the browser is asking for the microphone
//   listening  recording
//   writing    crowd is turning it into words
//   failed     `message` says why; `blob`, when there is one, can be tried again
// Start waits for the first three (newBoxPlan). The recording is held in this
// page alone, until its words arrive or you discard it.

const DICTATION_MAX_MS = 5 * 60 * 1000;
const DICTATION_RATE = 16000;  // SpeechToText.sampleRate
// Long enough for five minutes of speech, or a model's first download.
const DICTATION_WAIT_MS = 3 * 60 * 1000;

// crowd's `GET /dictation`, or null until it answers. The button is hidden
// while there is none, and where that machine can't transcribe.
let dictationOffer = null;

function dictationURL() {
  return '/dictation?locale=' + encodeURIComponent(navigator.language || '');
}

// On every open of New.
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

function dictationFail(d, message, blob, changed) {
  d.dictation = { state: 'failed', message, blob: blob || null };
  changed();
}

async function dictationStart(d, changed) {
  if (d.busy || dictationActive(d) || (d.dictation && d.dictation.blob)) return;
  if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia || typeof MediaRecorder === 'undefined') {
    dictationFail(d, window.isSecureContext === false
      ? 'The browser gives no microphone to a page opened over plain http. Open Crow on localhost or over https to dictate.'
      : 'This browser can’t record from a microphone.', null, changed);
    return;
  }
  const run = { state: 'asking', message: '', blob: null, stream: null, recorder: null, timer: null, abort: null, caret: null, live: null, heard: '' };
  d.dictation = run;
  changed();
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
      dictationWrite(d, run, changed);
    };
    recorder.start();
  } catch (e) {
    dictationRelease(run);
    if (d.dictation === run) dictationFail(d, dictationRefusal(e), null, changed);
    return;
  }
  run.state = 'listening';
  run.started = Date.now();
  run.timer = setInterval(() => {
    run.caret = dictationCaret(run.caret);
    // The microphone never stays on behind another page.
    if (!quickSpawnOnDraft() || Date.now() - run.started >= DICTATION_MAX_MS) dictationStop(d, changed);
    else changed();
  }, 1000);
  changed();
  dictationLive(d, run, changed);
}

// The words so far, in `run.heard`. Every failure in here is silent.
async function dictationLive(d, run, changed) {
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
      if (d.dictation === run) changed();
    };
    // Hung up by crowd: words that no longer follow you would mislead.
    socket.onclose = () => {
      if (run.live !== live) return;
      dictationLiveEnd(run);
      run.heard = '';
      if (d.dictation === run) changed();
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
function dictationStop(d, changed) {
  const run = d.dictation;
  if (!dictationActive(d)) return;
  if (run.state === 'asking') {
    d.dictation = null;
  } else if (run.state === 'listening') {
    run.state = 'writing';
    run.caret = dictationCaret(run.caret);
    clearInterval(run.timer);
    if (run.recorder.state !== 'inactive') run.recorder.stop();
  } else if (run.abort) {
    run.abort.abort();
  }
  changed();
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

async function dictationWrite(d, run, changed) {
  run.state = 'writing';
  run.abort = new AbortController();
  const timer = setTimeout(() => { run.late = true; run.abort.abort(); }, DICTATION_WAIT_MS);
  changed();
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
    dictationFail(d, 'What you said wasn’t written down: ' + failure + '.', run.blob, changed);
    return;
  }
  if (dictationOffer) dictationOffer.needs_download = false;
  if (!text) {
    dictationFail(d, 'No words were heard. Check which microphone is in use, and try again.', null, changed);
    return;
  }
  d.dictation = null;
  dictationInsert(d, text, run.caret);
  changed();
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

function dictationBox() {
  return document.querySelector('#board .qs-prompt');
}

// Where the words go: the caret, or the end of a selection, so they never
// replace it. `last` stands in while the box isn't on the page.
function dictationCaret(last) {
  const ta = dictationBox();
  return ta ? ta.selectionEnd : last;
}

function dictationInsert(d, words, caret) {
  const ta = dictationBox();
  // Typed a moment ago and not yet read.
  if (ta) d.text = ta.value;
  const at = Math.min(ta ? ta.selectionEnd : caret == null ? d.text.length : caret, d.text.length);
  const before = d.text.slice(0, at);
  const after = d.text.slice(at);
  // Chinese and Japanese put no space between words.
  const spaced = !/[\u3040-\u30ff\u3400-\u9fff]/.test(words);
  const lead = spaced && before && !/[\s(\[{"'“‘]$/.test(before) ? ' ' : '';
  const tail = spaced && after && !/^[\s.,;:!?)\]}"'”’]/.test(after) ? ' ' : '';
  d.text = before + lead + words + tail + after;
  if (!ta) return;
  ta.value = d.text;
  const end = at + lead.length + words.length;
  ta.setSelectionRange(end, end);
  // Ready to edit, unless you are doing something else by now.
  const focused = document.activeElement;
  if (!focused || focused === document.body || focused.classList.contains('nb-mic')) quickSpawnFocus();
}

// ---------------------------------------------------------------------------
// The button and its note
// ---------------------------------------------------------------------------

function dictationControl(d, changed) {
  const button = el('button', 'text-prompt-btn nb-attach nb-mic');
  button.type = 'button';
  button.hidden = true;
  button.appendChild(icon('mic', 16));
  const time = el('span', 'nb-mic-time');
  time.setAttribute('aria-hidden', 'true');
  button.appendChild(time);
  button.onclick = () => (dictationActive(d) ? dictationStop(d, changed) : dictationStart(d, changed));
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

function dictationRender(card, d, changed) {
  const run = d.dictation;
  const state = run ? run.state : '';
  const button = card.querySelector('.nb-mic');
  const listening = state === 'listening';
  button.hidden = !(dictationOffer && dictationOffer.available) && !run;
  button.disabled = !!d.busy || !!(run && run.blob && state === 'failed');
  button.classList.toggle('nb-mic-on', listening);
  button.setAttribute('aria-pressed', String(listening));
  const label = listening ? 'Stop dictation' : dictationActive(d) ? 'Cancel dictation' : 'Dictate';
  button.setAttribute('aria-label', label);
  button.title = listening ? 'Stop, and write down what you said (Esc)'
    : dictationActive(d) ? 'Stop waiting (Esc)'
      : 'Dictate. The machine crowd runs on turns your speech into text, and keeps no audio.';
  const seconds = listening ? Math.floor((Date.now() - run.started) / 1000) : 0;
  const time = listening ? Math.floor(seconds / 60) + ':' + String(seconds % 60).padStart(2, '0') : '';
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
    b.onclick = () => { act(); quickSpawnFocus(); };
    note.appendChild(b);
  };
  if (failed.blob) {
    action('Try again', () => {
      const retry = { state: 'writing', message: '', blob: failed.blob, stream: null, timer: null, caret: null };
      d.dictation = retry;
      dictationWrite(d, retry, changed);
    });
  }
  action(failed.blob ? 'Discard the recording' : 'Dismiss', () => { d.dictation = null; changed(); });
}

// Esc stops it wherever the focus is on New. A dialog over it keeps its own Esc.
document.addEventListener('keydown', (e) => {
  if (e.key !== 'Escape' || e.isComposing || !quickSpawnOnDraft() || !dictationActive(quickSpawnDraft) || modalDialogOpen()) return;
  e.preventDefault();
  e.stopPropagation();
  dictationStop(quickSpawnDraft, quickSpawnRerender);
}, true);
