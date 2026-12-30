'use strict';
// Crow web UI — record the screen with your voice in New (crow#2069) or in a
// session (agent-composer.js), and what an agent gets from the video. The draft
// `d` it is for has `files` (new-box-files.js) and a `place` (dictation.js).
//
// The browser's own capture does the recording: getDisplayMedia for the screen
// or window you pick, and the microphone, in one MediaRecorder. The desktop app
// is a web view with the same calls. When it stops, the recording is a file
// like a dropped one (new-box-files.js).
//
// An agent can't watch a video, so one recorded here, or attached in New, brings a transcript with times (crowd writes it, on this Mac) and stills
// (taken here, from a <video> and a canvas). Neither holds a start up for good:
// a video without them goes as its path, and the box says what is missing.

const NEW_BOX_RECORD_LIMIT_SECONDS = 10 * 60;
// Text stays readable at this rate, and ten minutes come to about 190 MB.
const NEW_BOX_RECORD_BITRATE = 2500000;
// H.264 and AAC first: it is what crowd can read the sound of.
const NEW_BOX_RECORD_TYPES = ['video/mp4;codecs=avc1.640033,mp4a.40.2', 'video/mp4', 'video/webm'];
const NEW_BOX_MAX_STILLS = 12;
const NEW_BOX_STILL_EDGE = 1568;  // the most a model reads of an image's long side
const NEW_BOX_STILL_WAIT_MS = 10000;
// Long enough for two hours of speech (five minutes of it take about 12 s), or
// a model's first download.
const NEW_BOX_READ_WAIT_MS = 5 * 60 * 1000;

// The recording now on: { d, recorder, tracks, held, entry, parts, bytes, started,
// timer, discard }, or null. One at a time, and it outlives the card, which is
// drawn again whenever the pane is.
let newBoxRecording = null;
// The pickers are open: not recording yet.
let newBoxRecordAsking = false;

function newBoxRecordOn() {
  return newBoxRecordAsking || !!newBoxRecording;
}

// Not on a phone (no screen capture), nor on plain http to another machine,
// where a browser gives a page no capture at all.
function newBoxCanRecord() {
  const media = typeof navigator !== 'undefined' && navigator.mediaDevices;
  return !!media && typeof media.getDisplayMedia === 'function' && typeof media.getUserMedia === 'function'
    && typeof MediaRecorder === 'function';
}

// "0:07", "12:30".
function newBoxClock(seconds) {
  const s = Math.max(0, Math.floor(seconds || 0));
  return Math.floor(s / 60) + ':' + String(s % 60).padStart(2, '0');
}

// `draft()` as in dictationControl.
function newBoxRecordControl(draft) {
  const button = composerTool('nb-record', 'screenRecord', 'Record your screen and voice',
    'Record your screen and what you say, up to ' + NEW_BOX_RECORD_LIMIT_SECONDS / 60 + ' minutes');
  button.hidden = !newBoxCanRecord();
  button.onclick = () => { const d = draft(); if (d) newBoxRecordStart(d); };
  return button;
}

// ---------------------------------------------------------------------------
// Recording
// ---------------------------------------------------------------------------

async function newBoxRecordStart(d) {
  if (d.busy || newBoxRecordOn() || dictationActive(d)) return;
  dictationHush((other) => other !== d);
  newBoxRecordAsking = true;
  d.place.changed();
  const held = d.files;
  const tracks = [];
  let failed = 'screen';
  try {
    // The screen first: a browser gives it only right after a press.
    const screen = await navigator.mediaDevices.getDisplayMedia({ video: { frameRate: { ideal: 15, max: 30 } }, audio: false });
    tracks.push(...screen.getTracks());
    failed = 'microphone';
    const voice = await navigator.mediaDevices.getUserMedia({ audio: true });
    tracks.push(...voice.getAudioTracks());
    failed = 'recorder';
    // The box was started, or another start's files put in it, meanwhile.
    if (d.files !== held || d.busy) { newBoxStopTracks(tracks); return; }
    newBoxRecordBegin(d, tracks);
  } catch (e) {
    newBoxStopTracks(tracks);
    const why = newBoxRecordRefusal(failed, e);
    if (why) alertModal(why, { title: 'Not recording' });
  } finally {
    newBoxRecordAsking = false;
    d.place.changed();
  }
}

function newBoxStopTracks(tracks) {
  for (const t of tracks) { try { t.stop(); } catch (_) { /* ended */ } }
}

// What to do about a refused recording. A picker you closed and a permission
// macOS withholds are the same error, so the words fit both.
function newBoxRecordRefusal(failed, e) {
  const name = (e && e.name) || '';
  if (name === 'NotAllowedError' && failed === 'screen') {
    return 'No screen or window was shared. If you weren’t asked to pick one, allow it on this computer: on a Mac, '
      + 'System Settings → Privacy & Security → Screen & System Audio Recording, then open Crow or the browser again.';
  }
  if (name === 'NotAllowedError' || name === 'SecurityError') {
    return 'Crow can’t use the microphone. Allow it for this page in the browser, and on a Mac also in '
      + 'System Settings → Privacy & Security → Microphone.';
  }
  if (failed === 'microphone' && name === 'NotFoundError') return 'No microphone was found.';
  return 'The recording couldn’t start: ' + ((e && e.message) || name || 'unknown error') + '.';
}

function newBoxRecordBegin(d, tracks) {
  const held = d.files;
  const type = NEW_BOX_RECORD_TYPES.find((t) => MediaRecorder.isTypeSupported(t));
  const recorder = new MediaRecorder(new MediaStream(tracks), Object.assign(
    { videoBitsPerSecond: NEW_BOX_RECORD_BITRATE, audioBitsPerSecond: 96000 }, type ? { mimeType: type } : {}));
  const entry = newBoxFileEntry('screen-recording.' + (/webm/.test(recorder.mimeType || type || '') ? 'webm' : 'mp4'), 'recording');
  entry.seconds = 0;
  const rec = { d, recorder, tracks, held, entry, parts: [], bytes: 0, started: Date.now(), timer: null, discard: false };
  recorder.ondataavailable = (e) => {
    if (!e.data || !e.data.size) return;
    rec.parts.push(e.data);
    rec.bytes += e.data.size;
    newBoxRecordTick(rec);
  };
  recorder.onstop = () => newBoxRecordEnded(rec);
  // What was recorded up to an error is kept: `stop` follows it.
  recorder.onerror = () => newBoxRecordStop();
  // "Stop sharing" in the browser or the menu bar, or the window closed.
  tracks[0].addEventListener('ended', () => newBoxRecordStop());
  recorder.start(1000);
  held.items.push(entry);
  newBoxRecording = rec;
  rec.timer = setInterval(() => newBoxRecordTick(rec), 500);
  newBoxRecordDrawBar();
}

// The clock, and the ends you didn't press: the time limit, the upload limit,
// and a box that now holds another start's files. Also run by each second of
// data, since a browser slows the timers of a page behind others.
function newBoxRecordTick(rec) {
  if (rec !== newBoxRecording) return;
  const seconds = Math.min(NEW_BOX_RECORD_LIMIT_SECONDS, (Date.now() - rec.started) / 1000);
  rec.entry.seconds = Math.floor(seconds);
  if (rec.d.files !== rec.held) { newBoxRecordDiscard(rec.entry.key); return; }
  if (seconds >= NEW_BOX_RECORD_LIMIT_SECONDS || rec.bytes > MAX_ARTIFACT_VIDEO_BYTES * 0.95) { newBoxRecordStop(); return; }
  newBoxRecordDrawBar();
  rec.d.place.changed();
}

function newBoxRecordStop() {
  const rec = newBoxRecording;
  if (!rec) return;
  rec.entry.seconds = Math.min(NEW_BOX_RECORD_LIMIT_SECONDS, Math.round((Date.now() - rec.started) / 1000));
  newBoxRecording = null;
  clearInterval(rec.timer);
  // `onstop` comes after the last data. A recorder that already stopped (its
  // tracks ended, or it failed) fires it on its own.
  try { if (rec.recorder.state !== 'inactive') rec.recorder.stop(); } catch (_) { newBoxRecordEnded(rec); }
  newBoxStopTracks(rec.tracks);
  newBoxRecordDrawBar();
}

// Stop and keep nothing, when `key` is the chip of the recording that is on.
function newBoxRecordDiscard(key) {
  const rec = newBoxRecording;
  if (!rec || rec.entry.key !== key) return;
  rec.discard = true;
  rec.held.items = rec.held.items.filter((f) => f !== rec.entry);
  newBoxRecordStop();
  rec.d.place.changed();
}

function newBoxRecordEnded(rec) {
  if (rec.done) return;
  rec.done = true;
  // It ended by itself: nothing has stopped the tracks or the clock yet.
  if (newBoxRecording === rec) newBoxRecordStop();
  const parts = rec.parts;
  rec.parts = [];
  if (rec.discard || !rec.held.items.includes(rec.entry)) return;
  if (!parts.length) {
    rec.held.items = rec.held.items.filter((f) => f !== rec.entry);
    rec.d.place.changed();
    alertModal('Nothing was recorded.', { title: 'Not recording' });
    return;
  }
  const file = new File(parts, rec.entry.name, { type: rec.entry.name.endsWith('.webm') ? 'video/webm' : 'video/mp4' });
  rec.entry.status = 'uploading';
  newBoxUploadFile(rec.held, rec.entry, file, () => rec.d.place.changed())
    .then((failure) => { if (failure) newBoxOfferDownload(file, failure); });
}

// The one copy of a recording whose upload failed is in the page: offer it.
async function newBoxOfferDownload(file, failure) {
  const save = await confirmModal('Couldn’t attach the recording: ' + failure.reason + '. Save it as a file instead?',
    { title: 'Attach failed', okLabel: 'Save it' });
  if (!save) return;
  const a = document.createElement('a');
  a.href = URL.createObjectURL(file);
  a.download = file.name;
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 60000);
}

// "● Recording 0:42 of 10:00  Stop  Discard", on whichever page you are.
let newBoxRecordBar = null;
function newBoxRecordDrawBar() {
  const rec = newBoxRecording;
  if (!rec) {
    if (newBoxRecordBar) newBoxRecordBar.remove();
    newBoxRecordBar = null;
    return;
  }
  let bar = newBoxRecordBar;
  if (!bar) {
    bar = newBoxRecordBar = el('div');
    bar.id = 'record-bar';
    bar.setAttribute('role', 'group');
    bar.setAttribute('aria-label', 'Screen recording');
    const stop = el('button', 'text-prompt-btn record-stop', 'Stop');
    stop.type = 'button';
    stop.onclick = () => { const on = newBoxRecording; newBoxRecordStop(); if (on) on.d.place.changed(); };
    const discard = el('button', 'text-prompt-btn record-discard', 'Discard');
    discard.type = 'button';
    discard.onclick = () => { if (newBoxRecording) newBoxRecordDiscard(newBoxRecording.entry.key); };
    bar.append(el('span', 'record-dot'), el('span', 'record-time'), stop, discard);
    document.body.appendChild(bar);
  }
  bar.querySelector('.record-time').textContent = 'Recording ' + newBoxClock(rec.entry.seconds)
    + ' of ' + newBoxClock(NEW_BOX_RECORD_LIMIT_SECONDS);
}

// ---------------------------------------------------------------------------
// What an agent gets from a video
// ---------------------------------------------------------------------------

// Its transcript and stills, uploaded beside it. Never throws, and ends by
// NEW_BOX_READ_WAIT_MS: Start waits for it.
async function newBoxReadVideo(held, entry, file, changed) {
  entry.extras = [];
  entry.stage = 'Transcribing…';
  changed();
  const late = new AbortController();
  const timer = setTimeout(() => late.abort(), NEW_BOX_READ_WAIT_MS);
  // Side by side, so a transcript that never comes doesn't cost the stills.
  const [transcript, stills] = await Promise.all([
    newBoxTranscript(held.draft, entry.name, late.signal),
    newBoxSendStills(held.draft, file, entry.seconds, late.signal),
  ]);
  clearTimeout(timer);
  if (!entry.seconds && stills.seconds) entry.seconds = Math.round(stills.seconds);
  const missing = [];
  if (transcript.name) entry.extras.push(transcript.name);
  else missing.push('No transcript. ' + transcript.reason);
  entry.extras.push(...stills.sent.map((s) => s.name));
  if (stills.sent.length) entry.poster = stills.sent[0].url || null;
  else missing.push('No stills. ' + (stills.reason ? 'The browser couldn’t read the video: ' + stills.reason + '.' : 'They couldn’t be uploaded.'));
  entry.note = missing.join(' ');
  entry.stage = '';
}

async function newBoxTranscript(draft, name, signal) {
  try {
    const res = await fetch('/artifacts/' + encodeURIComponent(draft) + '/' + encodeURIComponent(name)
      + '/transcript?lang=' + encodeURIComponent(navigator.language || 'en-US'), { method: 'POST', credentials: 'same-origin', signal });
    if (!res.ok) return { reason: 'crowd answered HTTP ' + res.status + '.' };
    const data = await res.json();
    return data && data.name ? { name: data.name } : { reason: (data && data.reason) || 'crowd gave no reason.' };
  } catch (_) {
    return { reason: signal.aborted
      ? 'crowd took too long. If it is downloading a speech model, that goes on without this page.'
      : 'The network failed.' };
  }
}

// Take the stills and upload them: { sent, seconds, reason }, with `sent` as
// crowd stored them, in time's order.
async function newBoxSendStills(draft, file, known, signal) {
  const { files, seconds, reason } = await newBoxStills(file, known)
    .catch((e) => ({ files: [], seconds: 0, reason: (e && e.message) || 'unknown error' }));
  const answers = await Promise.all(files.map((f) => uploadArtifact(draft, f, signal)));
  return { sent: answers.map((a) => a.data).filter((data) => data && data.name), seconds, reason };
}

// The times to take stills at: every five seconds, spread out to at most
// NEW_BOX_MAX_STILLS, each in the middle of its stretch.
function newBoxStillTimes(seconds) {
  if (!(seconds > 0)) return [0];
  const count = Math.min(NEW_BOX_MAX_STILLS, Math.max(1, Math.ceil(seconds / 5)));
  return Array.from({ length: count }, (_, i) => (i + 0.5) * seconds / count);
}

// One event of `video`, or an error when it can't play the file or takes too long.
function newBoxVideoEvent(video, name) {
  return new Promise((resolve, reject) => {
    const done = (then, value) => {
      clearTimeout(timer);
      video.removeEventListener(name, ok);
      video.removeEventListener('error', bad);
      then(value);
    };
    const ok = () => done(resolve);
    const bad = () => done(reject, new Error('it can’t play this kind of video'));
    const timer = setTimeout(() => done(reject, new Error('it took too long')), NEW_BOX_STILL_WAIT_MS);
    video.addEventListener(name, ok);
    video.addEventListener('error', bad);
  });
}

// JPEGs of the video, named with their time: { files, seconds, reason }. Those
// taken before a failure are kept.
async function newBoxStills(file, known) {
  const video = document.createElement('video');
  const url = URL.createObjectURL(file);
  const out = { files: [], seconds: 0, reason: '' };
  try {
    video.muted = true;
    video.playsInline = true;
    video.preload = 'auto';
    const loaded = newBoxVideoEvent(video, 'loadeddata');
    video.src = url;
    await loaded;
    // A recorded WebM doesn't say how long it is.
    out.seconds = Number.isFinite(video.duration) ? video.duration : known || 0;
    const scale = Math.min(1, NEW_BOX_STILL_EDGE / Math.max(video.videoWidth, video.videoHeight, 1));
    const canvas = document.createElement('canvas');
    canvas.width = Math.round(video.videoWidth * scale);
    canvas.height = Math.round(video.videoHeight * scale);
    if (!canvas.width || !canvas.height) throw new Error('it has no picture');
    for (const at of newBoxStillTimes(out.seconds)) {
      const seeked = newBoxVideoEvent(video, 'seeked');
      video.currentTime = at;
      await seeked;
      canvas.getContext('2d').drawImage(video, 0, 0, canvas.width, canvas.height);
      const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/jpeg', 0.8));
      if (!blob) throw new Error('a still couldn’t be made');
      const name = 'still-at-' + newBoxClock(at).replace(':', 'm') + 's.jpg';
      out.files.push(new File([blob], name, { type: 'image/jpeg' }));
    }
  } catch (e) {
    out.reason = (e && e.message) || 'unknown error';
  } finally {
    video.removeAttribute('src');
    try { video.load(); } catch (_) { /* gone */ }
    URL.revokeObjectURL(url);
  }
  return out;
}

// ---------------------------------------------------------------------------
// The chip
// ---------------------------------------------------------------------------

function newBoxDrawVideoChip(chip, f, label) {
  chip.classList.add('nb-video');
  chip.classList.toggle('recording', f.status === 'recording');
  const length = f.seconds ? newBoxClock(f.seconds) : '';
  const play = el('button', 'nb-video-play');
  play.type = 'button';
  play.disabled = !f.src;
  if (f.poster) {
    const img = document.createElement('img');
    img.src = f.poster;
    img.alt = '';
    play.appendChild(img);
  } else {
    play.textContent = f.status === 'recording' ? '● Recording' : f.stage ? f.stage : f.src ? '▶ Play' : 'Uploading…';
  }
  play.setAttribute('aria-label', f.src ? 'Play ' + label + (length ? ', ' + length : '') : label);
  play.onclick = () => openLightbox(f.src, label, 'video');
  chip.appendChild(play);
  if (length) chip.appendChild(el('span', 'nb-video-tag', length));
  if (f.stage) chip.title = label + ': ' + f.stage;
  else if (f.note) chip.title = label + '. ' + f.note;
}
