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
// #1715: the session's decision pages (`pages`) lead the strip as link tiles
// that open the page in a new tab, with a badge while items wait on a person.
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

  // --- #1715: the session's decision pages ----------------------------------
  // `pages` come first, each a link tile that opens the page in a new tab,
  // with a badge while items wait on a person. Nothing about a page goes
  // through /artifacts or the lightbox.
  const brief = {
    kind: 'page', url: 'https://claude.ai/artifact/Br1ef', title: 'Backlog Brief',
    surface: 'crow-backlog-brief', item_count: 3, waiting: 2, waiting_ids: ['b', 'c'],
  };
  const settled = {
    kind: 'page', url: 'https://claude.ai/artifact/D0ne', title: 'Triage',
    surface: 'crow-triage', item_count: 4, waiting: 0, waiting_ids: [],
  };
  const untitled = {
    kind: 'page', url: 'https://claude.ai/artifact/Fl4g', title: null,
    surface: 'flag-audit', item_count: null, waiting: null, waiting_ids: [],
  };
  T.rpc = async (method, params) => {
    if (method !== 'list-artifacts' || params.session_id !== SID) throw new Error('unexpected ' + method);
    return {
      images: [{ name: 'shot.png', url: `/artifacts/${SID}/shot.png` }],
      files: [{ name: 'shot.png', kind: 'image', url: `/artifacts/${SID}/shot.png` }],
      pages: [brief, settled, untitled],
    };
  };
  await T.refreshArtifacts(SID);
  check('strip is shown with pages and files', root.classList.contains('has-artifacts'));
  check('count covers pages and files', ($('.artifacts-count') || {}).textContent === '4');
  const withPages = $$('.artifacts-strip > *');
  check('pages lead the strip, in payload order, then the files',
    withPages.length === 4
      && withPages.slice(0, 3).every((t) => t.classList.contains('artifact-page'))
      && withPages[3].tagName === 'IMG');

  const pt = withPages[0];
  check('a page tile is a link to the page', pt.tagName === 'A' && pt.getAttribute('href') === brief.url);
  check('the link opens in a new tab with no opener',
    pt.getAttribute('target') === '_blank' && /noopener/.test(pt.getAttribute('rel') || ''));
  check('the tile shows the page title', (pt.querySelector('.artifact-page-name') || {}).textContent === 'Backlog Brief');
  check('the tile has a waiting badge with the count',
    (pt.querySelector('.artifact-page-waiting') || {}).textContent === '2');
  check('the tooltip says what waits', pt.title === 'Backlog Brief · 2 waiting on a decision');
  check('the tile has an accessible label',
    pt.getAttribute('aria-label') === 'Open Backlog Brief, 2 waiting on a decision');
  check('the tile fetches nothing', !pt.querySelector('img, video, iframe'));
  check('no page url is turned into an /artifacts url',
    !$$('.artifact-page').some((t) => (t.getAttribute('href') || '').includes('/artifacts/')));

  check('a page with nothing waiting has no badge',
    !withPages[1].querySelector('.artifact-page-waiting') && withPages[1].title === 'Triage · nothing waiting');
  check('a page with no items.json has no badge and is named by its surface',
    !withPages[2].querySelector('.artifact-page-waiting')
      && (withPages[2].querySelector('.artifact-page-name') || {}).textContent === 'flag-audit'
      && withPages[2].title === 'flag-audit');

  // The click reaches `window`, where the desktop app opens `_blank` links,
  // and opens no lightbox.
  let reachedWindow = null;
  const onWindowClick = (e) => {
    if (e.target && e.target.closest && e.target.closest('a.artifact-page')) {
      reachedWindow = e.target.closest('a.artifact-page').getAttribute('href');
      e.preventDefault(); // jsdom doesn't open tabs
    }
  };
  window.addEventListener('click', onWindowClick);
  pt.querySelector('.artifact-page-name').click();
  window.removeEventListener('click', onWindowClick);
  check('a click on a page tile reaches the window listener', reachedWindow === brief.url);
  check('a click on a page tile opens no lightbox', box().hidden === true);

  // Only an http(s) URL becomes a link.
  T.rpc = async () => ({
    files: [],
    pages: [{ kind: 'page', url: 'javascript:alert(1)', title: 'Injected', waiting: 1 }],
  });
  await T.refreshArtifacts(SID);
  const inert = $('.artifact-page');
  check('a non-http(s) page url renders an inert tile, not a link',
    !!inert && inert.tagName === 'SPAN' && !inert.hasAttribute('href') && !$('.artifacts-strip a'));
  check('a strip with only pages is shown', root.classList.contains('has-artifacts')
    && ($('.artifacts-count') || {}).textContent === '1');

  // An older daemon's `images` still pair with pages; a page always reads as one.
  const mixed = T.artifactEntries({
    images: [{ name: 'a.png', url: `/artifacts/${SID}/a.png` }],
    pages: [{ url: 'https://claude.ai/artifact/X', title: 'X' }],
  });
  check('pages lead the older `images` fallback too',
    mixed.length === 2 && mixed[0].kind === 'page' && mixed[1].kind === 'image');
  check('a session with no pages has only its files',
    T.artifactEntries({ files: [{ name: 'a.png', kind: 'image' }], pages: [] }).every((e) => e.kind !== 'page'));

  // No pages and no files: hidden.
  T.rpc = async () => ({ images: [], files: [], pages: [] });
  await T.refreshArtifacts(SID);
  check('strip hides with no pages and no files', !root.classList.contains('has-artifacts'));

  // --- #1757: the session's secondary links ---------------------------------
  // `links` follow the pages, in crowd's order (pinned, then newest), each a
  // tile that opens the URL in a new tab, with pin and remove buttons that
  // send edit-link. Only an http(s) URL becomes a link.
  const edits = [];
  let linksPayload = [
    { id: 'L1', label: 'Results dashboard', url: 'https://dash.example.com/run/7', pinned: true },
    { id: 'L2', label: 'Plan', url: 'https://claude.ai/artifact/plan' },
    { id: 'L3', label: 'Injected', url: 'javascript:alert(1)' },
  ];
  T.rpc = async (method, params) => {
    if (method === 'edit-link') { edits.push(params); return { updated: 1 }; }
    if (method === 'list-artifacts') {
      return { files: [{ name: 'a.png', kind: 'image', url: `/artifacts/${SID}/a.png` }],
               pages: [{ url: 'https://claude.ai/artifact/P', title: 'Decision' }],
               links: linksPayload };
    }
    throw new Error('unexpected ' + method);
  };
  await T.refreshArtifacts(SID);
  const ltiles = $$('.artifacts-strip > *');
  check('count covers pages, links and files', ($('.artifacts-count') || {}).textContent === '5');
  check('pages, then links, then files',
    ltiles[0].classList.contains('artifact-page') && ltiles[1].classList.contains('artifact-link')
      && ltiles[3].classList.contains('artifact-link') && ltiles[4].tagName === 'IMG');
  const pinnedTile = ltiles[1];
  const pinnedA = pinnedTile.querySelector('a.artifact-link-open');
  check('a link tile opens its URL in a new tab',
    !!pinnedA && pinnedA.getAttribute('href') === 'https://dash.example.com/run/7'
      && pinnedA.getAttribute('target') === '_blank' && /noopener/.test(pinnedA.getAttribute('rel')));
  check('a link tile shows its label',
    (pinnedTile.querySelector('.artifact-link-name') || {}).textContent === 'Results dashboard');
  check('a pinned link is marked and offers Unpin',
    pinnedTile.classList.contains('pinned')
      && (pinnedTile.querySelector('.artifact-link-pin') || {}).textContent === 'Unpin');
  check('a javascript: link is an inert tile', !ltiles[3].querySelector('a')
    && !!ltiles[3].querySelector('span.artifact-link-open'));
  ltiles[2].querySelector('.artifact-link-pin').click();
  ltiles[2].querySelector('.artifact-link-remove').click();
  await new Promise((r) => r());
  check('Pin sends edit-link pinned: true',
    edits.some((e) => e.link_id === 'L2' && e.session_id === SID && e.pinned === true));
  check('Remove hides the link with edit-link hidden: true',
    edits.some((e) => e.link_id === 'L2' && e.hidden === true));
  check('artifactEntries tags links as kind "link"',
    T.artifactEntries({ links: [{ id: 'x', url: 'https://a.b/' }] })[0].kind === 'link');
  check('an older daemon without `links` adds none',
    T.artifactEntries({ files: [], pages: [] }).length === 0);
  linksPayload = [];

  // --- #1772: an unchanged poll touches nothing -----------------------------
  // Every 5s poll used to empty the strip and make new <img>s, which WebKit
  // fetches and decodes again (the iPad flicker). Same entries → same nodes;
  // changed entries → the unchanged tiles are kept, only new ones are built.
  const count2 = () => ($('.artifacts-count') || {}).textContent;
  const shot = (n) => ({ name: `s${n}.png`, kind: 'image', url: `/artifacts/${SID}/s${n}.png` });
  let pollFiles = [shot(1), shot(2)];
  let pollPages = [{ url: 'https://claude.ai/artifact/P', title: 'Decision', waiting: 1 }];
  T.rpc = async (method) => {
    if (method === 'list-artifacts') return { files: pollFiles, pages: pollPages };
    if (method === 'tui-record-list') return { recordings: [] };
    throw new Error('unexpected ' + method);
  };
  await T.refreshArtifacts(SID);
  const imgs1 = $$('.artifacts-strip img');
  const header1 = $('.artifacts-header');
  const strip1 = $('.artifacts-strip');
  const page1 = $('.artifact-page');
  let mutations = 0;
  const observer = new window.MutationObserver((records) => { mutations += records.length; });
  observer.observe(root, { childList: true, subtree: true, attributes: true, characterData: true });
  await T.refreshArtifacts(SID);
  await T.refreshArtifacts(SID);
  await new Promise((r) => setImmediate(r));
  check('two polls with the same entries keep the same <img> nodes',
    imgs1.length === 2 && $$('.artifacts-strip img').every((n, i) => n === imgs1[i]));
  check('an unchanged poll keeps the header and the strip', $('.artifacts-header') === header1
    && $('.artifacts-strip') === strip1 && $('.artifact-page') === page1);
  check('an unchanged poll makes no DOM change at all', mutations === 0);
  observer.disconnect();

  // A new image lands and the page's count moves: only those tiles are new.
  pollFiles = [shot(3), shot(1), shot(2)];
  pollPages = [{ url: 'https://claude.ai/artifact/P', title: 'Decision', waiting: 2 }];
  await T.refreshArtifacts(SID);
  const imgs2 = $$('.artifacts-strip img');
  check('a changed list keeps the tiles of unchanged images',
    imgs2.length === 3 && imgs2[1] === imgs1[0] && imgs2[2] === imgs1[1]);
  check('the new image gets a new tile, in payload order',
    imgs2[0].getAttribute('src') === `/artifacts/${SID}/s3.png` && !imgs1.includes(imgs2[0]));
  check('a changed page entry is redrawn',
    $('.artifact-page') !== page1 && ($('.artifact-page-waiting') || {}).textContent === '2');
  check('the count follows the entries', count2() === '4' && $('.artifacts-header') === header1);

  // A removed image's tile goes; the rest stay.
  pollFiles = [shot(1)];
  await T.refreshArtifacts(SID);
  const imgs3 = $$('.artifacts-strip img');
  check('a removed image drops its tile and keeps the others',
    imgs3.length === 1 && imgs3[0] === imgs1[0] && count2() === '2');

  // A quick rewrite of the same file: name, size and whole-second mtime all
  // read the same, only `version` (size + millisecond mtime) moves. The tile
  // is new and its URL carries the version, so the browser can't hand back
  // the old picture from its in-memory cache.
  const quick = (version) => ({ name: 'q.png', kind: 'image', size: 3, mtime: '2026-12-18T00:00:00Z',
    version, url: `/artifacts/${SID}/q.png` });
  pollFiles = [quick('3-18c2a0b1f28')];
  await T.refreshArtifacts(SID);
  const q1 = $('.artifacts-strip img');
  check('an image with a version gets it as ?v= on its URL',
    !!q1 && q1.getAttribute('src') === `/artifacts/${SID}/q.png?v=3-18c2a0b1f28`);
  await T.refreshArtifacts(SID);
  check('the same version keeps the same tile', $('.artifacts-strip img') === q1);
  pollFiles = [quick('3-18c2a0b1f30')];
  await T.refreshArtifacts(SID);
  const q2 = $('.artifacts-strip img');
  check('a rewrite within the same second gets a new tile',
    !!q2 && q2 !== q1 && q2.getAttribute('src') === `/artifacts/${SID}/q.png?v=3-18c2a0b1f30`);
  q2.click();
  check('the lightbox opens the versioned URL',
    box().hidden === false && img().getAttribute('src') === `/artifacts/${SID}/q.png?v=3-18c2a0b1f30`);
  img().dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
  pollFiles = [shot(1)];
  await T.refreshArtifacts(SID);

  // Something else empties the strip (a board switch, an expired login): the
  // next poll draws it again rather than trusting the signature.
  root.innerHTML = '';
  await T.refreshArtifacts(SID);
  check('a strip emptied behind its back is drawn again on the next poll',
    $$('.artifacts-strip img').length === 1 && count2() === '2');
  pollFiles = []; pollPages = [];
  await T.refreshArtifacts(SID);
  check('no entries still hides the strip', !root.classList.contains('has-artifacts') && !root.firstChild);

  // The Recordings strip rides the same 5s poll and gets the same guard.
  const recs = { recordings: [{ recording_id: 'recAAAAAAAAAA', status: 'done' }] };
  T.rpc = async (method) => {
    if (method === 'list-artifacts') return { files: [] };
    if (method === 'tui-record-list') return recs;
    throw new Error('unexpected ' + method);
  };
  await T.refreshArtifacts(SID);
  await new Promise((r) => setImmediate(r));
  const recRootNow = realGet('detail-recordings');
  const chip1 = recRootNow.querySelector('.recording-chip');
  await T.refreshArtifacts(SID);
  await new Promise((r) => setImmediate(r));
  check('an unchanged recordings poll keeps the same chip node',
    !!chip1 && recRootNow.querySelector('.recording-chip') === chip1);
  recs.recordings = recs.recordings.concat([{ recording_id: 'recBBBBBBBBBB', status: 'done' }]);
  await T.refreshArtifacts(SID);
  await new Promise((r) => setImmediate(r));
  check('a changed recordings list is redrawn', recRootNow.querySelectorAll('.recording-chip').length === 2);
  recRootNow.innerHTML = ''; recRootNow.classList.remove('has-recordings');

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
