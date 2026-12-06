const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// #1587: attach files to the terminal without drag-and-drop. A phone can't drag
// a file into a browser tab, so before this it couldn't attach anything.
//   - the terminal's right-click / long-press menu offers "Attach file…";
//   - on a touch device the session header shows an Attach button by Reload;
//   - both open a hidden multi-file input whose picks take the drop path
//     (upload to the session's artifacts, paste the escaped paths, no Enter);
//   - on a touch device the terminal is not focused afterwards, so the
//     on-screen keyboard stays down;
//   - a refused upload is named in a visible notice instead of vanishing.
// The Chat composer's attach button is covered in chat.test.js.
const epilogue = `
;globalThis.__t = {
  set term(v){ term = v; },
  set activeTerminal(v){ activeTerminal = v; },
  get selectedId(){ return selectedId; },
  set selectedId(v){ selectedId = v; },
  set sessions(v){ sessions = v; },
  renderHeader(s){ return renderHeader(s); },
  setChatViewActive, openTerminalFilePicker, uploadDroppedFiles,
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="app">
       <div id="sidebar"></div>
       <main id="detail"><header id="detail-header"></header><div id="tabbar"></div>
       <div id="terminal-wrap"><div id="terminal"></div></div></main>
       <div id="board"></div>
     </div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.WebSocket.OPEN = 1;
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.clearTimeout = () => {};
window.requestAnimationFrame = () => 0;
let coarse = false;
window.matchMedia = (q) => ({ matches: coarse && q.includes('pointer: coarse'),
  addEventListener() {}, removeEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id)
  || (['terminal-file-input', 'attach-notice', 'chat-input', 'chat-attach'].includes(id)
    ? null : window.document.createElement('div'));

// Input .click() would open a native dialog; record which input asked instead.
const opened = [];
window.HTMLInputElement.prototype.click = function () { opened.push(this.id); };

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
const flush = async () => { for (let i = 0; i < 10; i++) await new Promise((r) => setImmediate(r)); };
const doc = window.document;

const uploads = [];
let fetchImpl = async (url, opts) => {
  const name = decodeURIComponent(opts.headers['X-Filename']);
  uploads.push({ url, name, type: opts.headers['Content-Type'] });
  if (name === 'huge.zip') return { ok: false, status: 413, json: async () => ({}) };
  return { ok: true, json: async () => ({ path: '/art/' + name }) };
};
window.fetch = (url, opts) => fetchImpl(url, opts);

function fakeTerm() {
  const t = { pasted: [], focused: 0, getSelection: () => '', selectAll() {}, clear() {} };
  t.paste = (s) => t.pasted.push(s);
  t.focus = () => { t.focused++; };
  return t;
}

const SID = 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA';
const wrap = realGet('terminal-wrap');
const menu = () => doc.querySelector('.ctx-menu');
const labels = () => Array.from(menu() ? menu().querySelectorAll('.ctx-item') : []).map((n) => n.textContent);
const rightClick = () => {
  const m = menu(); if (m) m.remove();
  const e = new window.Event('contextmenu', { bubbles: true, cancelable: true });
  e.clientX = 40; e.clientY = 40;
  wrap.dispatchEvent(e);
};
const pick = (files) => {
  const input = realGet('terminal-file-input');
  Object.defineProperty(input, 'files', { configurable: true, value: files });
  input.dispatchEvent(new window.Event('change'));
};

(async () => {
  console.log('terminal menu: Attach file…');
  let term = fakeTerm();
  T.term = term;
  T.activeTerminal = { id: 't1', window: 1, agent_surface: false };
  T.selectedId = null;
  rightClick();
  check('no session selected → no Attach item', !labels().includes('Attach file…'));
  T.selectedId = SID;
  rightClick();
  check('offered right after Paste', labels().slice(0, 2).join('|') === 'Paste|Attach file…');
  const item = Array.from(menu().querySelectorAll('.ctx-item')).find((n) => n.textContent === 'Attach file…');
  item.dispatchEvent(new window.Event('click', { bubbles: true }));
  check('clicking it opens the terminal file picker', opened.join() === 'terminal-file-input' && !menu());
  const input = realGet('terminal-file-input');
  check('…a hidden multi-file input', !!input && input.type === 'file' && input.multiple && input.hidden);

  console.log('a pick takes the drop path');
  pick([{ name: 'a.txt', type: 'text/plain' }, { name: 'my b.md', type: '' }]);
  await flush();
  check('each file uploads to the session artifacts', uploads.length === 2
    && uploads.every((u) => u.url === '/artifacts/' + SID) && uploads[1].type === 'application/octet-stream');
  check('escaped paths paste in one go, with no Enter', term.pasted.length === 1
    && term.pasted[0] === '/art/a.txt /art/my\\ b.md ');
  check('desktop: the terminal takes focus', term.focused === 1);
  check('picking the same file again still fires (value reset)', input.value === '');

  console.log('touch device');
  coarse = true;
  term = fakeTerm(); T.term = term;
  uploads.length = 0;
  pick([{ name: 'photo.jpg', type: 'image/jpeg' }]);
  await flush();
  check('the path pastes', term.pasted.join() === '/art/photo.jpg ');
  check('the terminal is not focused, so the keyboard stays down', term.focused === 0);

  console.log('a refused upload is named, not dropped silently');
  term = fakeTerm(); T.term = term;
  uploads.length = 0;
  pick([{ name: 'huge.zip', type: 'application/zip' }, { name: 'ok.txt', type: 'text/plain' }]);
  await flush();
  const notice = realGet('attach-notice');
  check('the notice names the file and the reason', !!notice && !notice.hidden
    && notice.getAttribute('role') === 'alert'
    && notice.textContent === 'Couldn’t attach huge.zip: over the 10 MB limit.');
  check('the files that did upload still paste', term.pasted.join() === '/art/ok.txt ');
  if (notice) notice.hidden = true;
  uploads.length = 0;
  term = fakeTerm(); T.term = term;
  pick([{ name: 'movie.mov', type: 'video/quicktime', size: 50 * 1024 * 1024 },
    { name: 'gone.txt', type: 'text/plain' }]);
  fetchImpl = async (url, opts) => {
    uploads.push({ name: decodeURIComponent(opts.headers['X-Filename']) });
    throw new TypeError('Failed to fetch');
  };
  await flush();
  check('over the cap: refused before any bytes go up', !uploads.some((u) => u.name === 'movie.mov'));
  check('both failures are listed, one per line', !notice.hidden
    && notice.textContent === 'Couldn’t attach movie.mov: over the 10 MB limit.\n'
      + 'Couldn’t attach gone.txt: the upload did not reach Crow.'
    && term.pasted.length === 0);
  fetchImpl = async (url, opts) => {
    const name = decodeURIComponent(opts.headers['X-Filename']);
    uploads.push({ name, type: opts.headers['Content-Type'], body: opts.body });
    return { ok: true, json: async () => ({ path: '/art/' + name }) };
  };

  console.log('switching sessions mid-upload');
  term = fakeTerm(); T.term = term;
  let release;
  const prevFetch = fetchImpl;
  fetchImpl = () => new Promise((r) => { release = () => r({ ok: true, json: async () => ({ path: '/art/late.png' }) }); });
  pick([{ name: 'late.png', type: 'image/png' }]);
  await flush();
  T.selectedId = 'BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB';
  release();
  await flush();
  check('the path does not paste into the other session\'s terminal', term.pasted.length === 0);
  fetchImpl = prevFetch;
  T.selectedId = SID;

  console.log('HEIC photos are re-encoded as JPEG where the browser can decode them');
  uploads.length = 0;
  window.createImageBitmap = async () => ({ width: 4, height: 3, close() {} });
  window.HTMLCanvasElement.prototype.getContext = () => ({ drawImage() {} });
  window.HTMLCanvasElement.prototype.toBlob = function (cb, type) { cb(new window.Blob(['x'], { type })); };
  pick([new window.File(['heic'], 'IMG_0001.HEIC', { type: 'image/heic' })]);
  await flush();
  check('uploaded as IMG_0001.jpg, image/jpeg', uploads.length === 1
    && uploads[0].name === 'IMG_0001.jpg' && uploads[0].type === 'image/jpeg');
  uploads.length = 0;
  window.createImageBitmap = async () => { throw new Error('cannot decode'); };
  pick([new window.File(['heic'], 'IMG_0002.heic', { type: '' })]);
  await flush();
  check('a browser that cannot decode HEIC sends the original', uploads.length === 1
    && uploads[0].name === 'IMG_0002.heic');
  uploads.length = 0;
  pick([new window.File(['png'], 'shot.png', { type: 'image/png' })]);
  await flush();
  check('other images are not touched', uploads.length === 1 && uploads[0].name === 'shot.png'
    && uploads[0].type === 'image/png');

  console.log('header Attach button');
  const headerBtn = () => Array.from(doc.querySelectorAll('#detail-header .actions-cluster > .action-btn'))
    .find((b) => b.classList.contains('action-btn-attach')) || null;
  const s = { id: SID, name: 'w', status: 'active', kind: 'work' };
  T.sessions = [s];
  coarse = false;
  T.renderHeader(s);
  check('desktop: no header button (drag-and-drop and the menu cover it)', !headerBtn());
  coarse = true;
  T.renderHeader(s);
  const btn = headerBtn();
  check('touch: an Attach button follows Reload', !!btn
    && btn.previousElementSibling && btn.previousElementSibling.classList.contains('action-btn-reload'));
  check('…enabled with a terminal attached', btn && !btn.disabled);
  opened.length = 0;
  btn.click();
  check('…and opens the terminal file picker', opened.join() === 'terminal-file-input');
  T.renderHeader({ id: SID, name: 'm', status: 'active', kind: 'manager' });
  check('a Manager gets it too', !!headerBtn());
  T.activeTerminal = null;
  T.renderHeader(s);
  check('disabled with no terminal', headerBtn() && headerBtn().disabled);
  T.activeTerminal = { id: 't1', window: 1, agent_surface: false };
  T.setChatViewActive(true);
  T.renderHeader(s);
  check('hidden while Chat is showing (the composer has its own)', !headerBtn());
  T.setChatViewActive(false);

  console.log(failed ? `\n${failed} FAILED` : '\nall passed');
  process.exit(failed ? 1 : 0);
})();
