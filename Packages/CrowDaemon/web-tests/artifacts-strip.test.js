const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// #1592: the session's Artifacts strip lists images and videos from
// `list-artifacts`' `files` (falling back to `images` from an older daemon).
// A video is a play tile; clicking it opens the lightbox's <video>, and Esc or
// a backdrop click closes it and stops playback. A click on the player itself
// must not close it.
// #1594: switching sessions swaps the strips at once (cached artifacts or
// none, recordings emptied, lightbox closed) and drops late answers.
const epilogue = `
;globalThis.__t = {
  refreshArtifacts(id){ return refreshArtifacts(id); },
  renderArtifactsStrip(){ return renderArtifactsStrip(); },
  artifactEntries(r){ return artifactEntries(r); },
  set selectedId(v){ selectedId = v; },
  get selectedId(){ return selectedId; },
  set rpc(v){ rpc = v; },
  get artifactsBySession(){ return artifactsBySession; },
  selectSession(id, o){ return selectSession(id, o); },
  set refreshTerminals(fn){ refreshTerminals = fn; },
  // #1594: selectSession runs for real; silence what would paint the rest of
  // the shell or talk to xterm.
  stub() {
    renderSidebar = function () {};
    renderHeader = function () {};
    ensureTerminal = function () {};
    fitTerminal = function () {};
    refreshLive = async function () {};
  },
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="app"></div>
     <div id="sidebar"></div>
     <header id="detail-header"></header>
     <div id="detail-artifacts"></div>
     <div id="detail-recordings"></div>
     <div id="tabbar"></div>
     <div id="board"></div>
     <div id="lightbox" hidden><img id="lightbox-img" alt=""><video id="lightbox-video" controls playsinline preload="metadata" hidden></video></div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
// jsdom doesn't implement media playback; record the calls instead.
const media = { pauses: 0, loads: 0 };
window.HTMLMediaElement.prototype.pause = function () { media.pauses++; };
window.HTMLMediaElement.prototype.load = function () { media.loads++; };
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}

const SID = 'CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC';
const doc = window.document;
const $ = (sel) => doc.querySelector(sel);
const $$ = (sel) => [...doc.querySelectorAll(sel)];
const box = () => realGet('lightbox');
const img = () => realGet('lightbox-img');
const video = () => realGet('lightbox-video');

function esc() {
  doc.dispatchEvent(new window.KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
}

(async () => {
  T.selectedId = SID;

  // --- A new daemon: `files` with kinds --------------------------------------
  T.rpc = async (method, params) => {
    if (method !== 'list-artifacts' || params.session_id !== SID) throw new Error('unexpected ' + method);
    return {
      images: [{ name: 'shot.png', url: `/artifacts/${SID}/shot.png` }],
      files: [
        { name: 'film.mp4', kind: 'video', url: `/artifacts/${SID}/film.mp4` },
        { name: 'shot.png', kind: 'image', url: `/artifacts/${SID}/shot.png` },
      ],
    };
  };
  await T.refreshArtifacts(SID);

  const root = realGet('detail-artifacts');
  check('strip is shown when the session has artifacts', root.classList.contains('has-artifacts'));
  check('strip label reads "Artifacts"', ($('.artifacts-label') || {}).textContent === 'Artifacts');
  check('count covers images and videos', ($('.artifacts-count') || {}).textContent === '2');

  const tiles = $$('.artifacts-strip > *');
  check('one tile per file, in payload order', tiles.length === 2);
  const vt = tiles[0];
  check('video renders as a button tile, not an <img>',
    vt.tagName === 'BUTTON' && vt.classList.contains('artifact-video'));
  check('video tile shows a play glyph', (vt.querySelector('.artifact-video-glyph') || {}).textContent === '▶');
  check('video tile shows its name', (vt.querySelector('.artifact-video-name') || {}).textContent === 'film.mp4');
  check('video tile has an accessible label', vt.getAttribute('aria-label') === 'Play film.mp4');
  check('video tile fetches nothing up front', !vt.querySelector('img, video'));
  check('image still renders as an <img> thumb',
    tiles[1].tagName === 'IMG' && tiles[1].getAttribute('src') === `/artifacts/${SID}/shot.png`);

  // --- Click the video tile: the lightbox plays it --------------------------
  vt.click();
  check('lightbox opens on a video click', box().hidden === false);
  check('the <video> is shown with the artifact url',
    video().hidden === false && video().getAttribute('src') === `/artifacts/${SID}/film.mp4`);
  check('the <video> has controls, playsinline and metadata preload',
    video().hasAttribute('controls') && video().hasAttribute('playsinline')
      && video().getAttribute('preload') === 'metadata');
  check('the <img> is hidden while a video plays', img().hidden === true && !img().getAttribute('src'));

  // A click on the player (scrub, play, volume) is its own.
  video().dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
  check('a click on the video does not close the lightbox', box().hidden === false);

  // Esc closes and stops playback.
  const pausesBefore = media.pauses;
  esc();
  check('Esc closes the lightbox', box().hidden === true);
  check('closing pauses the video', media.pauses > pausesBefore);
  check('closing drops the video src (no background download)', !video().hasAttribute('src'));
  check('closing reloads the emptied element to abort the fetch', media.loads > 0);
  check('the <video> is hidden again', video().hidden === true);

  // Backdrop click closes and stops playback too.
  vt.click();
  check('lightbox reopens', box().hidden === false && video().hasAttribute('src'));
  const pauses2 = media.pauses;
  box().dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
  check('a backdrop click closes the lightbox', box().hidden === true);
  check('a backdrop click pauses the video', media.pauses > pauses2);
  check('a backdrop click drops the video src', !video().hasAttribute('src'));

  // An image after a video: the image shows, the video stays stopped.
  vt.click();
  tiles[1].click();
  check('an image click shows the <img>',
    img().hidden === false && img().getAttribute('src') === `/artifacts/${SID}/shot.png`);
  check('an image click hides and stops the video', video().hidden === true && !video().hasAttribute('src'));
  img().dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
  check('a click on the zoomed image still closes it', box().hidden === true);

  // --- An older daemon: `images` only ---------------------------------------
  T.rpc = async () => ({ images: [{ name: 'a.png', url: `/artifacts/${SID}/a.png` }] });
  await T.refreshArtifacts(SID);
  const old = $$('.artifacts-strip > *');
  check('falls back to `images` when `files` is absent',
    old.length === 1 && old[0].tagName === 'IMG' && old[0].getAttribute('src') === `/artifacts/${SID}/a.png`);
  check('fallback entries are images', T.artifactEntries({ images: [{ name: 'a.png' }] })[0].kind === 'image');
  check('a payload with neither key is empty', T.artifactEntries({}).length === 0);

  // --- No artifacts: the strip hides ----------------------------------------
  T.rpc = async () => ({ images: [], files: [] });
  await T.refreshArtifacts(SID);
  check('strip hides with no artifacts', !root.classList.contains('has-artifacts'));

  // --- A failed RPC: empty, not a throw -------------------------------------
  T.rpc = async () => { throw new Error('boom'); };
  await T.refreshArtifacts(SID);
  check('a failed list leaves the strip empty', !root.classList.contains('has-artifacts'));

  // --- #1594: switching sessions swaps the strips before any RPC returns ----
  // The RPCs are held open so the checks see what selectSession paints
  // synchronously, then each answer is released by hand.
  T.stub();
  const A = 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA';
  const B = 'BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB';
  const calls = [];
  T.rpc = (method, params) => new Promise((resolve, reject) => {
    calls.push({ method, params, resolve, reject });
  });
  const pending = (method, sid) =>
    calls.find((c) => c.method === method && c.params && c.params.session_id === sid && !c.done);
  const answer = async (method, sid, value) => {
    const c = pending(method, sid);
    if (!c) throw new Error('no pending ' + method + ' for ' + sid);
    c.done = true;
    c.resolve(value);
    await flush();
  };
  const flush = () => new Promise((r) => setImmediate(r));
  let terminalsInFlight = false;
  T.refreshTerminals = () => { terminalsInFlight = true; return new Promise(() => {}); }; // never lands
  const recRoot = realGet('detail-recordings');
  const fileA = (n) => ({ name: `a${n}.png`, kind: 'image', url: `/artifacts/${A}/a${n}.png` });
  const fileB = { name: 'b.mp4', kind: 'video', url: `/artifacts/${B}/b.mp4` };
  const count = () => ($('.artifacts-count') || {}).textContent;
  const recordings = (n) => ({ recordings: Array.from({ length: n }, (_, i) => ({ recording_id: 'rec' + i + 'xxxxxxxx', status: 'done' })) });

  // On A, with its artifacts and recordings showing and a video playing.
  delete T.artifactsBySession[B];
  T.artifactsBySession[A] = [fileA(1), { name: 'a.mp4', kind: 'video', url: `/artifacts/${A}/a.mp4` }];
  T.selectedId = A;
  T.renderArtifactsStrip();
  recRoot.classList.add('has-recordings');
  recRoot.innerHTML = '<div class="artifacts-header">Recordings (1)</div>';
  $('.artifact-video').click();
  check('setup: A shows its strip and a playing video',
    root.classList.contains('has-artifacts') && box().hidden === false && video().hasAttribute('src'));

  // A → B, nothing cached for B: hidden right away.
  const pausesSwitch = media.pauses;
  T.selectSession(B); // not awaited: list-terminals never answers
  check('switch to an uncached session hides the strip before any RPC returns',
    !root.classList.contains('has-artifacts') && !root.querySelector('.artifacts-strip'));
  check('switch empties the Recordings strip right away',
    !recRoot.classList.contains('has-recordings') && recRoot.innerHTML === '');
  check('switch closes the lightbox showing the old session\'s video', box().hidden === true);
  check('switch stops that video', media.pauses > pausesSwitch && !video().hasAttribute('src'));
  check('list-artifacts is requested while list-terminals is still in flight',
    terminalsInFlight && !!pending('list-artifacts', B));

  await answer('list-artifacts', B, { files: [fileB] });
  check('B\'s strip paints when its list lands',
    root.classList.contains('has-artifacts') && count() === '1' && !!$('.artifact-video'));
  check('the recordings fetch for B follows the artifacts list', !!pending('tui-record-list', B));

  // B → A, A cached: its strip shows right away, then updates on refresh.
  T.selectSession(A);
  check('switch to a cached session shows its strip right away',
    root.classList.contains('has-artifacts') && count() === '2'
      && $$('.artifacts-strip > *')[0].getAttribute('src') === `/artifacts/${A}/a1.png`);

  // B's recordings answer arrives late, after we left B.
  await answer('tui-record-list', B, recordings(2));
  check('a late recordings answer for a session already left is dropped',
    !recRoot.classList.contains('has-recordings') && recRoot.innerHTML === '');

  await answer('list-artifacts', A, { files: [fileA(1), fileA(2), fileA(3)] });
  check('the cached strip updates when A\'s refresh lands', count() === '3');
  await answer('tui-record-list', A, recordings(1));
  check('the current session\'s recordings still paint',
    recRoot.classList.contains('has-recordings') && !!recRoot.querySelector('.recording-chip'));

  // A late list-artifacts for B (a 5s poll in flight at the switch) doesn't
  // repaint A's strip either.
  T.refreshArtifacts(B);
  await answer('list-artifacts', B, { files: [] });
  check('a late artifacts answer for B leaves A\'s strip', count() === '3');

  // Re-selecting the session you're on keeps the open lightbox and recordings.
  $$('.artifacts-strip > *')[0].click();
  T.selectSession(A);
  check('re-selecting the same session keeps the lightbox open', box().hidden === false);
  check('re-selecting the same session keeps its recordings', recRoot.classList.contains('has-recordings'));

  if (failed) { console.log(`\n${failed} check(s) failed`); process.exit(1); }
  console.log('\nall artifacts-strip checks passed');
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
