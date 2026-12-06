const fs = require('fs');
const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource, WEB } = require('./load-client');

// CROW-1587: a file picker for the terminal. A phone can't drag a file into a
// browser tab, so before this the terminal had no way to take one at all.
// Covers the "Attach file…" item in the terminal's right-click / long-press
// menu, the touch-only header button, the upload-and-paste path behind both
// (shared with the drop), the no-focus rule on touch, and the failure alert.
const epilogue = `
;globalThis.__t = {
  set term(v){ term = v; },
  set activeTerminal(v){ activeTerminal = v; },
  set selectedId(v){ selectedId = v; },
  renderHeader, showTerminalMenu, openTerminalFilePicker, uploadDroppedFiles,
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="app">
       <main id="detail"><header id="detail-header"></header>
       <div id="terminal-wrap"><div id="terminal"></div></div></main>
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
window.TextEncoder = TextEncoder;
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
let coarse = false;
window.matchMedia = (q) => ({ matches: /coarse/.test(q) ? coarse : false });

const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id)
  || (['terminal-file-input'].includes(id) ? null : window.document.createElement('div'));

const ctx = dom.getInternalVMContext();
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run (app.js threw before it)'); process.exit(2); }

let pass = 0, fail = 0;
const check = (name, cond) => { if (cond) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };
const flush = async () => { for (let i = 0; i < 10; i++) await new Promise((r) => setImmediate(r)); };
const doc = window.document;

const uploads = [];
window.fetch = async (url, opts) => {
  const name = decodeURIComponent(opts.headers['X-Filename']);
  uploads.push({ url, name });
  if (name === 'huge.mov') return { ok: false, status: 413, json: async () => ({}) };
  if (name === 'offline.txt') throw new Error('network');
  return { ok: true, json: async () => ({ path: '/art/' + name }) };
};

function setup({ sid = 'S-1', withTerm = true, active = true } = {}) {
  const m = doc.querySelector('.ctx-menu');
  if (m) m.remove();
  doc.querySelectorAll('.modal-dialog-backdrop').forEach((b) => b.remove());
  uploads.length = 0;
  const calls = [];
  const term = withTerm ? {
    getSelection: () => '',
    selectAll() {}, clear() {},
    focus: () => calls.push('focus'),
    paste: (t) => calls.push('paste:' + t),
  } : null;
  T.term = term;
  T.selectedId = sid;
  T.activeTerminal = active ? { id: 't1', window: 1, agent_surface: false } : null;
  return calls;
}
const rightClick = () => T.showTerminalMenu({ preventDefault() {}, clientX: 10, clientY: 10 });
const menuLabels = () => Array.from(doc.querySelectorAll('.ctx-menu .ctx-item')).map((n) => n.textContent);
const clickItem = (label) => Array.from(doc.querySelectorAll('.ctx-menu .ctx-item'))
  .find((n) => n.textContent === label).dispatchEvent(new window.Event('click', { bubbles: true }));
const pick = (input, files) => {
  Object.defineProperty(input, 'files', { configurable: true, value: files });
  input.dispatchEvent(new window.Event('change', { bubbles: true }));
};
const alertText = () => { const b = doc.querySelector('.modal-dialog-backdrop'); return b ? b.textContent : ''; };

(async () => {
  console.log('The terminal menu offers Attach file…:');
  {
    setup();
    rightClick();
    check('the item sits after Paste', menuLabels().indexOf('Attach file…') === menuLabels().indexOf('Paste') + 1);
    clickItem('Attach file…');
    const input = realGet('terminal-file-input');
    check('it creates a hidden multi-file input on the page', !!input && input.type === 'file' && input.multiple
      && input.classList.contains('file-picker-input') && input.parentNode === doc.body);
    check('the menu closes', !doc.querySelector('.ctx-menu'));
  }

  console.log('\nNo session, no item:');
  {
    setup({ sid: null });
    rightClick();
    check('Attach file… is absent with nothing selected', !menuLabels().includes('Attach file…'));
  }

  console.log('\nPicking pastes the escaped paths (desktop):');
  {
    const calls = setup();
    let opened = 0;
    const input = realGet('terminal-file-input');
    input.click = () => { opened++; };
    T.openTerminalFilePicker();
    check('the same input is reused and opened', opened === 1 && doc.querySelectorAll('#terminal-file-input').length === 1);
    pick(input, [{ name: 'a.txt', type: 'text/plain', size: 1 }, { name: 'my file.md', type: '', size: 1 }]);
    await flush();
    check('each file uploads to the selected session', uploads.length === 2 && uploads[0].url === '/artifacts/S-1');
    check('paths paste through xterm, space-separated, no Enter',
      calls.includes('paste:/art/a.txt /art/my\\ file.md ') && !calls.some((c) => c.includes('\r')));
    check('a mouse pointer focuses the terminal first', calls[0] === 'focus');
    check('the input is reset so the same file fires again', input.value === '');
  }

  console.log('\nOn touch, attaching does not focus the terminal:');
  {
    coarse = true;
    const calls = setup();
    pick(realGet('terminal-file-input'), [{ name: 'p.png', type: 'image/png', size: 1 }]);
    await flush();
    check('the path is pasted', calls.includes('paste:/art/p.png '));
    check('term.focus() is not called (no keyboard pop-up)', !calls.includes('focus'));
    coarse = false;
  }

  console.log('\nThe drop path shares the rule:');
  {
    coarse = true;
    const calls = setup();
    await T.uploadDroppedFiles([{ name: 'd.txt', type: 'text/plain', size: 1 }]);
    check('a drop on a touch device pastes without focusing', calls.join('|') === 'paste:/art/d.txt ');
    coarse = false;
  }

  console.log('\nA failed upload is named, and the rest of the batch still lands:');
  {
    const calls = setup();
    pick(realGet('terminal-file-input'), [
      { name: 'huge.mov', type: 'video/quicktime', size: 1 },
      { name: 'ok.txt', type: 'text/plain', size: 1 },
      { name: 'offline.txt', type: 'text/plain', size: 1 },
    ]);
    await flush();
    check('the good file is pasted', calls.includes('paste:/art/ok.txt '));
    check('…without focusing the terminal under the alert (keys would reach the PTY)', !calls.includes('focus'));
    check('one alert names both failures and why', doc.querySelectorAll('.modal-dialog-backdrop').length === 1
      && alertText().includes('Couldn’t attach 2 files: huge.mov (over the 10 MB upload limit); offline.txt (network error).'));
    const calls2 = setup();
    pick(realGet('terminal-file-input'), [{ name: 'huge.mov', type: 'video/quicktime', size: 1 }]);
    await flush();
    check('when every file fails nothing is pasted, the alert still shows',
      calls2.length === 0 && alertText().includes('Couldn’t attach huge.mov: over the 10 MB upload limit.'));
  }

  console.log('\nA session switch mid-upload does not paste into the new session:');
  {
    const calls = setup({ sid: 'S-A' });
    const realFetch = window.fetch;
    let release;
    window.fetch = (url) => { uploads.push({ url }); return new Promise((r) => {
      release = () => r({ ok: true, json: async () => ({ path: '/art/late.png' }) }); }); };
    pick(realGet('terminal-file-input'), [{ name: 'late.png', type: 'image/png', size: 1 }]);
    await flush();
    T.selectedId = 'S-B'; // selectSession stores the new id before it awaits
    release();
    await flush();
    check('the file still uploads to the session it was picked in', uploads.length === 1 && uploads[0].url === '/artifacts/S-A');
    check('…but nothing is pasted or focused once another session is on screen', calls.length === 0);
    window.fetch = realFetch;
  }

  console.log('\nNo terminal yet: the picker does not open:');
  {
    setup({ withTerm: false });
    let opened = 0;
    realGet('terminal-file-input').click = () => { opened++; };
    T.openTerminalFilePicker();
    check('openTerminalFilePicker is a no-op without a terminal', opened === 0);
  }

  console.log('\nHeader Attach button on touch only:');
  {
    const s = { id: 'S-1', name: 'work', status: 'active', kind: 'work', links: [] };
    setup();
    T.renderHeader(s);
    check('a mouse pointer gets no header button (right-click + drop cover it)',
      !doc.querySelector('#detail-header .action-attach'));
    coarse = true;
    setup();
    T.renderHeader(s);
    const btn = doc.querySelector('#detail-header .action-attach');
    check('a touch pointer gets an Attach button beside Reload', !!btn
      && btn.previousElementSibling && btn.previousElementSibling.classList.contains('action-btn-reload')
      && btn.textContent === 'Attach');
    check('…enabled with a terminal attached', btn.disabled === false);
    let opened = 0;
    realGet('terminal-file-input').click = () => { opened++; };
    btn.click();
    check('…and it opens the terminal picker', opened === 1);
    setup({ active: false });
    T.renderHeader(s);
    check('disabled while no terminal is attached', doc.querySelector('#detail-header .action-attach').disabled === true);
    coarse = false;
    const css = fs.readFileSync(WEB + 'app.css', 'utf8');
    check('Chat view hides it (the composer has its own)',
      /#app\.chat-active \.action-btn\.action-attach \{ display: none; \}/.test(css));
    check('the hidden inputs stay offscreen, not display:none (iOS)',
      /\.file-picker-input \{[^}]*left: -10000px;[^}]*opacity: 0;/.test(css));
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
