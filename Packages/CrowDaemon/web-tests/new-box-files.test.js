const { JSDOM } = require('jsdom');
const vm = require('vm');
const { loadClientSource } = require('./load-client');

// Files attached to New (new-box-files.js), through the real client scripts
// under jsdom with a stubbed rpc and fetch:
//   - a drop anywhere on the page, a paste in the box and the paperclip each
//     upload to one made-up folder and show a chip that can be removed;
//   - Start waits for an upload, then sends the folder and the stored names
//     with spawn-child or create-manager, and the next box has none;
//   - a link start that has no first message, and another machine, say the
//     files can't go with it;
//   - a refused start, and a Couldn't start row put back, keep their files;
//   - a failed upload is said and leaves no chip.
const epilogue = `
;globalThis.__t = {
  render(list){ sessions = list; sessionsLoaded = true; selectionMode = false; lastSidebarSig = null; renderSidebar(); },
  set rpc(v){ rpc = v; },
  get draft(){ return quickSpawnDraft; },
  get pending(){ return quickSpawnPending; },
  rerender(){ quickSpawnRerender(); },
  plan(d){ return newBoxPlan(d); },
  leave(){ selectedBoard = null; },
  back(){ selectedBoard = 'new-session'; },
  opened: [], alerts: [],
  stub(){
    const t = globalThis.__t;
    selectSession = function (id) { t.opened.push(id); selectedBoard = null; document.getElementById('board').innerHTML = ''; };
    alertModal = function (m) { t.alerts.push(m); return Promise.resolve(); };
    confirmModal = function () { return Promise.resolve(true); };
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
window.setTimeout = () => 0;
window.clearTimeout = () => {};
window.requestAnimationFrame = () => 0;
window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id) || window.document.createElement('div');

const uploads = [];
let holdUpload = null;
let uploadStatus = 200;
window.fetch = async (url, opts) => {
  if (!String(url).startsWith('/artifacts/')) return { ok: true, status: 200, json: async () => ({}) };
  const original = decodeURIComponent(opts.headers['X-Filename']);
  uploads.push({ url, name: original });
  if (holdUpload) await holdUpload;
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
async function openNew() {
  doc.getElementById('sidebar').querySelector('.nav-plus').click();
  await drain();
}

(async () => {
  T.render([]);
  await openNew();

  console.log('Attaching');
  const over = drag('dragover', doc.body, []);
  check('a file dragged beside the box is taken, and the box is marked',
    over.defaultPrevented && board.querySelector('.qs-box').classList.contains('drop-target'));
  check('dragged text is left alone', !drag('dragover', doc.body, [], ['text/plain']).defaultPrevented);
  const dropped = drag('drop', doc.body, [file('shot.png')]);
  await drain();
  check('a drop beside the box attaches, and never opens the file', dropped.defaultPrevented && chips().length === 1);
  check('the mark goes', !board.querySelector('.qs-box').classList.contains('drop-target'));
  check('an image shows as a thumbnail', !!chips()[0].querySelector('img') && chips()[0].title === 'shot.png');

  const paste = new window.Event('paste', { bubbles: true, cancelable: true });
  paste.clipboardData = { files: [file('pasted.png')], items: [], types: ['Files'] };
  ta().dispatchEvent(paste);
  await drain();
  check('a pasted screenshot attaches', paste.defaultPrevented && chips().length === 2);

  const picker = board.querySelector('#nb-file-input');
  let clicked = 0;
  picker.click = () => { clicked++; };
  board.querySelector('.nb-attach').click();
  check('the paperclip opens the file picker', clicked === 1);
  Object.defineProperty(picker, 'files', { configurable: true, value: [file('app.log', 'text/plain')] });
  picker.dispatchEvent(new window.Event('change'));
  await drain();
  check('a picked file attaches, by name', chips().length === 3 && chips()[2].textContent.startsWith('app.log'));
  const folder = uploads[0].url;
  check('all in one folder of the box\'s own', /^\/artifacts\/[0-9a-f-]{36}$/.test(folder) && uploads.every((u) => u.url === folder));
  chips()[1].querySelector('button').click();
  check('× removes one', chips().length === 2 && !chips().some((c) => c.title === 'pasted.png'));
  check('with no text, the line asks what to do with them', planText() === 'Say what you want done with the 2 attached files.');
  enter();
  await drain();
  check('and Enter starts nothing', !last('spawn-child'));

  console.log('\nStarting');
  type('Fix the header');
  let release;
  holdUpload = new Promise((r) => { release = r; });
  drag('drop', board, [file('late.png')]);
  await drain();
  check('Start waits for an upload', board.querySelector('.qs-send').disabled && planText().startsWith('Attaching'));
  enter();
  await drain();
  check('so does Enter', !last('spawn-child'));
  release(); holdUpload = null;
  await drain();
  refuse = Object.assign(new Error('widgets isn\'t cloned'), { code: -32000 });
  enter();
  await drain();
  const sent = last('spawn-child').attachments;
  check('spawn-child gets the folder and the stored names', !!sent && '/artifacts/' + sent.draft === folder
    && sent.names.join() === 'drop-0a1b2c3d-shot.png,drop-0a1b2c3d-app.log,drop-0a1b2c3d-late.png');
  check('a refused start keeps its files', chips().length === 3 && ta().value === 'Fix the header');
  refuse = null;
  enter();
  await drain();
  check('one that goes through opens the session', T.opened.join() === 's-new');
  T.render([]);
  await openNew();
  check('and the next box has no files', chips().length === 0 && ta().value === '');

  console.log('\nA background start that is refused');
  type('Fix the footer');
  drag('drop', board, [file('footer.png')]);
  await drain();
  check('a new start has a folder of its own', uploads[uploads.length - 1].url !== folder);
  let reject;
  server['spawn-child'] = () => new Promise((_, r) => { reject = r; });
  board.querySelector('.qs-send-next').click();
  await drain();
  drag('drop', board, [file('other.png')]);
  await drain();
  reject(Object.assign(new Error('no'), { code: -32000 }));
  await drain();
  check('doesn\'t replace files dropped since', chips().length === 1 && chips()[0].title === 'other.png');
  check('but waits on a Couldn\'t start row', T.pending.length === 1 && T.pending[0].state === 'failed');
  doc.querySelector('.quick-spawn-row').click();
  await drain();
  check('which puts its own files back', chips().length === 1 && chips()[0].title === 'footer.png' && ta().value === 'Fix the footer');

  console.log('\nWhere files can\'t go');
  type('https://github.com/acme/widgets/issues/7');
  check('an issue link says so, and Start is off',
    /don’t go with this link/.test(planText()) && board.querySelector('.qs-send').disabled);
  type('Look into the footer');
  const elsewhere = Object.assign({}, T.draft, { elsewhere: true });
  check('nor to another machine', T.plan(elsewhere).blocked === true && /this machine only/.test(T.plan(elsewhere).text));

  console.log('\nA Manager');
  const repo = board.querySelector('.qs-repo');
  repo.value = '/manager';
  repo.dispatchEvent(new window.Event('change', { bubbles: true }));
  type('');
  check('takes files with no text', planText() === 'Starts a Claude Manager in Corveil with the attached file as its first message.');
  enter();
  await drain();
  check('create-manager gets them', last('create-manager').attachments.names.join() === 'drop-0a1b2c3d-footer.png'
    && !('prompt' in last('create-manager')));

  console.log('\nA failed upload');
  T.render([]);
  await openNew();
  uploadStatus = 413;
  drag('drop', board, [file('huge.mov', 'video/quicktime')]);
  await drain();
  check('is said, and leaves no chip', chips().length === 0 && /huge\.mov: over the 500 MB/.test(T.alerts[0] || ''));

  T.leave();
  check('off New, a drop is not this box\'s', !drag('drop', doc.body, [file('x.png')]).defaultPrevented);

  console.log(failed ? `\n${failed} FAILED` : '\nall ok');
  process.exit(failed ? 1 : 0);
})();
