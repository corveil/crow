const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// #1592: the session's Artifacts strip lists images and videos from
// `list-artifacts`' `files` (falling back to `images` from an older daemon).
// A video is a play tile; clicking it opens the lightbox's <video>, and Esc or
// a backdrop click closes it and stops playback. A click on the player itself
// must not close it.
const epilogue = `
;globalThis.__t = {
  refreshArtifacts(id){ return refreshArtifacts(id); },
  renderArtifactsStrip(){ return renderArtifactsStrip(); },
  artifactEntries(r){ return artifactEntries(r); },
  set selectedId(v){ selectedId = v; },
  set rpc(v){ rpc = v; },
  get artifactsBySession(){ return artifactsBySession; },
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="app"></div>
     <div id="sidebar"></div>
     <header id="detail-header"></header>
     <div id="detail-artifacts"></div>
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

  if (failed) { console.log(`\n${failed} check(s) failed`); process.exit(1); }
  console.log('\nall artifacts-strip checks passed');
})().catch((e) => { console.log('FATAL', e); process.exit(1); });
