const vm = require('vm');
const { JSDOM } = require('jsdom');
const { loadClientSource } = require('./load-client');
const F = require('./fixtures/machines');

// The Machines page (machines-graph.js decides what is on it, machines-map.js
// draws it), while the `machines.map` trial flag is on. How it fits and reads
// in a real browser is layout.test.js's.

const epilogue = `
;ensureTerminal = () => {}; // no xterm in jsdom
globalThis.__t = {
  setRpc(fn) { rpc = fn; },
  refreshSessions: () => refreshSessions(),
  refreshBoard: (key) => refreshBoard(key),
  selectBoard: (key) => selectBoard(key),
  refreshMachines: (force) => refreshMachines(force),
  listAge(ms) { machinesListAt = Date.now() - ms; },
  graph: (data, here) => machinesGraph(data, here),
  steps: (data, here) => machinesNextSteps(data, here, machinesGraph(data, here)),
  layout: (g, w) => machinesLayout(g, w),
  hood: (g, id) => [...machinesNeighborhood(g, id)],
  route: (h) => machinesClientRoute(h),
  rows: (chips, w) => mmapChipRows(chips, w),
  expire() { clearPageDataOnExpiry(); },
  held: () => [machinesPage, machinesGraphNow].filter(Boolean).length,
  get selectedBoard() { return selectedBoard; },
  get selectedId() { return selectedId; },
};
`;

const MARKUP = `<!doctype html><html><body>
  <div id="app"><aside id="sidebar"></aside><main id="detail">
    <header id="detail-header"></header><div id="tabbar"></div>
    <div id="terminal-wrap"><div id="terminal"></div></div>
    <div id="board"></div><div id="detail-empty"><div class="empty-msg"></div></div>
  </main></div><div id="statusbar"></div>
</body></html>`;

let pass = 0;
let fail = 0;
const check = (name, cond) => {
  if (cond) { pass++; console.log('  ✓ ' + name); }
  else { fail++; console.log('  ✗ ' + name); }
};
const copy = (x) => JSON.parse(JSON.stringify(x));
const settle = async () => { for (let i = 0; i < 10; i++) await new Promise((r) => setImmediate(r)); };

// `answer[method]` may be a value, an Error, or a function of the params.
function load(scene, hash) {
  const dom = new JSDOM(MARKUP, { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' + (hash || '') });
  const { window } = dom;
  window.WebSocket = function () {
    return { send() {}, close() {}, set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
  };
  window.setInterval = () => 0;
  window.setTimeout = () => 0;
  window.requestAnimationFrame = () => 0;
  window.matchMedia = () => ({ matches: false, addListener() {}, addEventListener() {} });
  window.fetch = () => Promise.resolve({ ok: false, json: () => Promise.reject(new Error('n/a')) });
  const realGet = window.document.getElementById.bind(window.document);
  window.document.getElementById = (x) => realGet(x) || window.document.createElement('div');
  const ctx = dom.getInternalVMContext();
  try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'client.js' }); }
  catch (e) { console.log('[load warn]', e.message); }
  const T = ctx.__t;
  if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }
  const answer = Object.assign({ 'list-terminals': { terminals: [] }, 'get-config': { config: '{}', dev_root: '/dev' } }, F.answers(copy(scene)));
  const calls = [];
  T.setRpc(async (method, params) => {
    calls.push([method, params]);
    let a = answer[method];
    if (typeof a === 'function') a = await a(params);
    if (a instanceof Error) throw a;
    return a === undefined ? {} : a;
  });
  const called = (method) => calls.filter((c) => c[0] === method);
  return { T, window, answer, called, doc: window.document, board: window.document.getElementById('board') };
}
const pillOf = (doc) => [...doc.querySelectorAll('.nav-pill')].find((p) => p.textContent.includes('Machines'));
const text = (n) => (n ? n.textContent : '');
const cardOf = (board, name) => [...board.querySelectorAll('.mmap-node')].find((c) => text(c.querySelector('.mmap-name')) === name);
const pick = (board, name) => { cardOf(board, name).click(); return board.querySelector('.mmap-detail'); };

const HERE = { hostname: 'localhost', isLocal: true, isApp: false, counts: { needs: 0, working: 1, idle: 0 } };
const here = (flags, over) => Object.assign({}, HERE, { flags }, over);
const nodeNamed = (g, name) => g.nodes.find((n) => n.name === name);
const wiresOf = (g, name) => g.wires.filter((w) => w.from === nodeNamed(g, name).id || w.to === nodeNamed(g, name).id);

(async () => {
  console.log('Flag off: no page');
  {
    const { T, doc, board, called } = load({ ...F.FULL, flags: {} });
    await T.refreshSessions();
    check('no Machines pill', !pillOf(doc));
    T.selectBoard('machines');
    await settle();
    check('its address says it is a trial', text(board).includes('crow flag on machines.map'));
    check('and nothing is read', !called('machines-peers-get').length && !called('machine-get').length && !called('machines-list').length);
  }

  console.log('One machine, nothing else on');
  {
    const { T, doc, window, board, called } = load(F.ALONE);
    await T.refreshSessions();
    pillOf(doc).click();
    await settle();
    check('the pill opens #/machines', T.selectedBoard === 'machines' && window.location.hash === '#/machines');
    check('the pill reads as selected', pillOf(doc).classList.contains('active'));
    check('this browser, this machine, and one wire', board.querySelectorAll('.mmap-node').length === 2
      && board.querySelectorAll('.mmap-wires .mmap-wire').length === 1 && text(board.querySelector('.mmap-pill')) === 'Local');
    check('its build is on the card', text(cardOf(board, 'Laptop')).includes('Crow 1.2.3+abc1234'));
    check('its sessions are counted from the sidebar', text(cardOf(board, 'Laptop').querySelector('.mmap-chips')) === '1 needs you2 working1 idle');
    check('its details are open from the start', text(board.querySelector('.mmap-detail h3')) === 'Laptop');
    check('each session links to itself', !!board.querySelector('.mmap-detail a[href="#/sessions/S3"]'));
    check('a finished one is not listed', !text(board).includes('shipped'));
    check('it says what to do next', [...board.querySelectorAll('.mmap-command')].map(text).join()
      === 'crow flag on machines.tailnet,crow flag on machines.identity');
    check('Corveil is not asked', !called('machines-list').length);
  }

  console.log('A session link after the list reorders');
  for (const id of ['S1', 'S2', 'S3', 'S4']) {
    const { T, board, answer } = load(F.ALONE);
    await T.refreshSessions();
    T.selectBoard('machines');
    await settle();
    const names = () => [...board.querySelectorAll('.mmap-session a')].map(text).join();
    const before = names();
    const kept = board.querySelector('.mmap-session a');
    // S3 no longer needs anything, so it leaves the top.
    answer['list-sessions'].sessions = F.SESSIONS.map((s) => (s.id === 'S3' ? { ...s, needs_you: [] } : s));
    await T.refreshSessions();
    await settle();
    const link = board.querySelector('.mmap-session a[href="#/sessions/' + id + '"]');
    const named = F.SESSIONS.find((s) => s.id === id).name;
    const moved = names() !== before && board.querySelector('.mmap-session a') === kept;
    const reads = text(link) === named;
    link.click();
    await new Promise((r) => setTimeout(r, 20));
    check(id + ': the link opens the session it names', moved && reads && T.selectedId === id);
  }

  console.log('Opened by its address');
  {
    const { T, board } = load(F.ALONE, '#/machines');
    T.selectBoard('machines');
    check('it loads before the flags are known', text(board).includes('Loading'));
    await T.refreshSessions();
    await settle();
    check('then draws itself', !!cardOf(board, 'Laptop'));
  }

  console.log('Everything on');
  {
    const { T, board, called, doc, window } = load(F.FULL);
    await T.refreshSessions();
    T.selectBoard('machines');
    await settle();
    check('each machine once, this one first, then by how well it is',
      [...board.querySelectorAll('.mmap-node.machine .mmap-name')].map(text).join() === 'Laptop,Mac mini,Linux box in the closet,Studio');
    check('a dash of its own for each state', ['live', 'ready', 'control', 'down'].every((s) => board.querySelector('.mmap-wires .' + s)));
    check('the summary says what it leaves out', text(board.querySelector('.mmap-summary'))
      === '2 of 4 machines up · 4 working · 2 need you · 1 stuck (not counting 2 machines whose sessions aren’t known)');
    check('Corveil is asked with the sessions', called('machines-list').length === 1 && called('machines-list')[0][1].sessions === true);

    let detail = pick(board, 'Mac mini');
    check('another machine’s sessions are named', ['nightly-import', 'refund-flow', 'count-stock'].every((n) => text(detail).includes(n)));
    check('a finished one is not', !text(detail).includes('gone'));
    check('what needs you comes first', text(detail.querySelector('.mmap-session-name')) === 'refund-flow');
    check('a PR is linked', !!detail.querySelector('a[href="https://github.com/acme/api/pull/12"]'));
    check('a javascript: link is not', !detail.querySelector('a[href^="javascript"]'));
    check('its own page opens in a tab', detail.querySelector('.mmap-open').href === 'https://mac-mini.example.ts.net/'
      && detail.querySelector('.mmap-open').rel.includes('noopener'));
    detail = pick(board, 'Linux box in the closet');
    check('a machine that doesn’t answer has no such button', !detail.querySelector('.mmap-open'));
    check('and its sessions are not known, with the reason', text(detail).includes('Sessions: not known') && text(detail).includes('Corveil doesn’t list this machine'));
    detail = pick(board, 'Studio');
    check('an old report is not shown as current', text(detail).includes('The last report is from') && !text(detail).includes('left-open'));
    check('nor is an old load', !text(detail).includes('CPU'));
    board.querySelector('.mmap-pill.down').click();
    check('a wire has details too', text(board.querySelector('.mmap-detail')).includes('timed out'));
    check('what isn’t drawn is listed', text(board.querySelector('.mmap-off')).includes('nas') && text(board.querySelector('.mmap-off')).includes('old-laptop'));
    check('there is nothing left to do', !board.querySelector('.mmap-next'));

    console.log('A poll');
    const card = cardOf(board, 'Mac mini');
    card.focus();
    board.querySelector('.mmap-off').open = true;
    await T.refreshBoard('machines');
    await settle();
    check('keeps the card and its focus', cardOf(board, 'Mac mini') === card && doc.activeElement === card);
    check('keeps the open list', board.querySelector('.mmap-off').open);
    check('asks Corveil once a minute at most', called('machines-list').length === 1 && called('machines-peers-get').length > 1);
    T.listAge(61000);
    await T.refreshBoard('machines');
    await settle();
    check('and again after that', called('machines-list').length === 2);
    board.querySelector('[data-refresh]').click();
    await settle();
    check('Check now asks at once', called('machines-list').length === 3 && called('machines-peers-get').pop()[1].refresh === true);

    console.log('One hop');
    const over = (node) => { const e = new window.Event('pointerover', { bubbles: true }); node.dispatchEvent(e); };
    over(cardOf(board, 'Mac mini'));
    const hit = [...board.querySelectorAll('.mmap-node.hit .mmap-name')].map(text).join();
    check('lights the machine and what it is wired to', hit === 'This browser,Mac mini,Corveil' && board.querySelector('.mmap').classList.contains('dim'));
    check('and its two wires only', board.querySelectorAll('.mmap-wires .hit').length === 2);
    board.querySelector('.mmap-page').dispatchEvent(new window.Event('pointerleave'));
    check('leaving ends it', !board.querySelector('.hit') && !board.querySelector('.mmap.dim'));
    cardOf(board, 'Studio').focus();
    over(cardOf(board, 'Mac mini'));
    cardOf(board, 'Mac mini').focus();
    check('moving the focus by a click keeps it', cardOf(board, 'Mac mini').classList.contains('hit'));
    board.querySelector('.mmap-page').dispatchEvent(new window.Event('pointerleave'));

    console.log('The list');
    board.querySelector('[data-view="list"]').click();
    check('is remembered in this browser', window.localStorage.getItem('crow.machines.view') === 'list' && !board.querySelector('.mmap'));
    check('a card names its wires', text(cardOf(board, 'Mac mini')).includes('Tailscale: ready, in a tab of its own'));
    cardOf(board, 'Studio').click();
    check('a card opens in place', text(cardOf(board, 'Studio').nextElementSibling).includes('Sessions: not known')
      && cardOf(board, 'Studio').getAttribute('aria-expanded') === 'true');
    cardOf(board, 'Studio').click();
    check('and closes', !board.querySelector('.mmap-detail'));
  }

  console.log('When something can’t be read');
  {
    const { T, board, answer } = load(F.FULL);
    await T.refreshSessions();
    T.selectBoard('machines');
    await settle();
    answer['machines-peers-get'] = new Error('tailscaled is gone');
    await T.refreshBoard('machines');
    await settle();
    check('it says so and keeps the last answer', text(board.querySelector('.mmap-error')).includes('tailscaled is gone') && !!cardOf(board, 'Linux box in the closet'));

    const late = {};
    answer['machines-peers-get'] = () => new Promise((r) => { late.old = r; });
    const first = T.refreshBoard('machines');
    await settle();
    answer['machines-peers-get'] = F.FULL.peers;
    await T.refreshBoard('machines');
    late.old(F.ALONE.peers);
    await first;
    await settle();
    check('a late answer never replaces a newer one', !!cardOf(board, 'Linux box in the closet') && !board.querySelector('.mmap-error'));
  }

  console.log('A slow Corveil');
  {
    const { T, board, answer } = load(F.FULL);
    let reply;
    answer['machines-list'] = () => new Promise((done) => { reply = done; });
    await T.refreshSessions();
    T.selectBoard('machines');
    await settle();
    check('the rest is drawn without waiting for it', !!cardOf(board, 'Mac mini') && !cardOf(board, 'Studio'));
    check('sessions aren’t known, because it is still being asked', text(pick(board, 'Mac mini')).includes('Still asking Corveil'));
    await T.refreshBoard('machines');
    await settle();
    reply(F.FULL.list);
    await settle();
    check('its answer counts, though a poll has passed', !!cardOf(board, 'Studio'));
    board.querySelector('[data-refresh]').click();
    await settle();
    check('Check now waits for it', board.querySelector('[data-refresh]').disabled);
    reply(F.FULL.list);
    await settle();
    check('and is then ready again', !board.querySelector('[data-refresh]').disabled);
  }

  console.log('A session that waits for more than its agent');
  {
    const scene = copy(F.FULL);
    const mac = scene.list.machines.find((m) => m.machine_uid === F.MINI);
    mac.sessions = [F.session('R1', 'busy', 'working', { stuck_reasons: ['checks_failing'] }), F.session('R2', 'wedged', 'idle', { stuck_reasons: ['auto_merge_stuck'] }),
      F.session('R3', 'ship-or-hold', 'idle', { stuck_reasons: ['waiting_on_input'] })];
    scene.list.errors = [{ base_url: 'https://other.example.com', error: 'HTTP 502' }];
    const { T, board } = load(scene);
    await T.refreshSessions();
    T.selectBoard('machines');
    await settle();
    const rows = [...pick(board, 'Mac mini').querySelectorAll('.mmap-session')].map(text);
    check('each says why, what waits for you first', rows.join('|') === 'ship-or-holdNeeds you|wedgedMerge stuck|busyWorkingChecks failing');
    check('the summary counts them', text(board.querySelector('.mmap-summary')).includes('2 need you · 1 stuck'));
    check('and another Corveil that failed is named', text(board.querySelector('.mmap-detail')).includes('Corveil couldn’t be read: HTTP 502. It may have more.'));
  }

  console.log('A flag turned on while the page is open');
  {
    const off = copy(F.FULL);
    off.flags['machines.fleet'] = false;
    off.list.sessions_flag.on = false;
    off.list.machines.forEach((m) => { delete m.sessions; });
    const { T, board, answer, called } = load(off);
    await T.refreshSessions();
    T.selectBoard('machines');
    await settle();
    check('off, it says so', text(pick(board, 'Mac mini')).includes('It is off here'));
    answer['list-sessions'].flags = F.FULL.flags;
    let reply;
    answer['machines-list'] = () => new Promise((done) => { reply = done; });
    await T.refreshSessions();
    await settle();
    check('Corveil is asked again at once', called('machines-list').length === 2 && text(pick(board, 'Mac mini')).includes('Still asking Corveil'));
    reply(F.FULL.list);
    await settle();
    check('and the sessions come', text(board.querySelector('.mmap-detail')).includes('nightly-import'));
  }

  console.log('The sign-in ends');
  {
    const { T, board, answer } = load(F.FULL);
    await T.refreshSessions();
    T.selectBoard('machines');
    await settle();
    pick(board, 'Mac mini');
    let reply;
    answer['machines-peers-get'] = () => new Promise((done) => { reply = done; });
    T.refreshBoard('machines');
    await settle();
    const page = board.querySelector('.mmap-page');
    T.expire();
    check('the page, its graph and its names are gone', T.held() === 0 && !page.isConnected && !text(board));
    reply(F.FULL.peers);
    await settle();
    check('and a late answer brings nothing back', T.held() === 0 && !text(board));
  }

  console.log('What is drawn, and what isn’t');
  {
    const { T } = load(F.FULL);
    const all = F.FULL.flags;
    const draw = (change, over) => { const d = copy(F.FULL); change(d); return T.graph(d, here(over || all)); };
    const why = (change, flags) => { const s = nodeNamed(draw(change, flags), 'Mac mini').sessions; return s.known ? 'known' : s.why; };
    const mini = (d) => d.list.machines.find((r) => r.machine_uid === F.MINI);

    check('ids match whatever their case', draw((d) => { mini(d).machine_uid = F.MINI.toLowerCase(); }).nodes.length === 6);
    check('no sessions reported is not "none"', why((d) => { mini(d).sessions = []; }).includes('Either none is open'));
    check('a failed read gives its error', why((d) => { mini(d).sessions = null; d.list.sessions_errors = [{ base_url: F.BASE + '/', error: 'HTTP 403' }]; }) === 'Corveil couldn’t say: HTTP 403');
    check('with machines.fleet off, it says so', why((d) => { d.list.sessions_flag.on = false; delete mini(d).sessions; }, { ...all, 'machines.fleet': false }).includes('off here'));
    const one = (over) => { const s = nodeNamed(draw((d) => { mini(d).sessions = [F.session('R1', 'one', 'idle', over)]; }), 'Mac mini'); return s.chips.map((c) => c.text).join(); };
    check('idle, with a PR that waits for Ship or Hold, needs you', one({ stuck_reasons: ['waiting_on_input'] }) === '1 needs you');
    check('so does one that works meanwhile', one({ activity: 'working', stuck_reasons: ['waiting_on_input'] }) === '1 needs you');
    check('idle with a stuck merge or rebase is stuck, not idle', one({ stuck_reasons: ['auto_merge_stuck'] }) === '1 stuck' && one({ stuck_reasons: ['checks_failing', 'auto_rebase_stuck'] }) === '1 stuck');
    check('a working one stays working', one({ activity: 'working', stuck_reasons: ['auto_rebase_stuck'] }) === '1 working');
    check('failing checks alone leave it idle, as on its own machine', one({ stuck_reasons: ['checks_failing'] }) === '1 idle');
    check('only finished sessions reported: none is open', one({ activity: 'done', status: 'completed' }) === 'No open sessions');
    check('finished and old is still not known', one({ activity: 'done', status: 'completed', stale: true }) === 'Sessions not known');
    const refusal = F.BASE + ' answered HTTP 401: This API key is gateway-only: it works for model requests under /v1';
    const noList = (over) => (d) => Object.assign(d.list, { machines: [] }, over);
    check('a Corveil that failed is not one that doesn’t list it', why(noList({ errors: [{ base_url: F.BASE, error: 'HTTP 502' }] })) === 'Corveil couldn’t be read: HTTP 502');
    check('nor is a key that couldn’t be read', why(noList({ warning: 'a key didn’t resolve' })) === 'Corveil couldn’t be read: a key didn’t resolve.');
    check('a Corveil that answered and lacks it still says so', why(noList({})).includes('doesn’t list this machine'));
    check('a second Corveil that failed is named before "none"', why((d) => { mini(d).sessions = []; d.list.errors = [{ base_url: 'https://other.example.com', error: 'HTTP 502' }]; }).includes('HTTP 502'));
    check('a gateway-only key gives its own next step', (() => {
      const d = copy(F.FULL);
      noList({ errors: [{ base_url: F.BASE, error: refusal }] })(d);
      return T.steps(d, here(all)).map((s) => s.title).join() === 'Let Crow read your machines from Corveil';
    })());
    check('a stale load sample is not shown', !nodeNamed(draw((d) => { mini(d).skip = 'stale_sample'; }), 'Mac mini').lines.join().includes('CPU'));

    const checkIn = (over) => wiresOf(draw((d) => Object.assign(d.machine.destinations[0], over)), 'Laptop').find((w) => w.route === 'Check-in');
    check('a good check-in is control only', checkIn({}).state === 'control');
    check('one that fails is down, with its error', checkIn({ consecutive_failures: 2, last_error: 'HTTP 500' }).state === 'down'
      && JSON.stringify(checkIn({ consecutive_failures: 2, last_error: 'HTTP 500' }).facts).includes('HTTP 500'));
    check('so is a paused one', checkIn({ paused: 'HTTP 403' }).state === 'down');
    check('one not answered yet is waiting', checkIn({ last_ok_at: null }).state === 'waiting');

    const second = { base_url: F.BASE + '/', workspaces: ['OrgTwo'], last_ok_at: null, last_error: 'HTTP 403', consecutive_failures: 9, paused: 'feature_disabled' };
    for (const order of ['push', 'unshift']) {
      const ins = wiresOf(draw((d) => d.machine.destinations[order](second)), 'Laptop').filter((w) => w.route === 'Check-in');
      const facts = JSON.stringify(ins[0].facts);
      check('two orgs on one host (' + order + '): one wire, the failure shown, both named', ins.length === 1 && ins[0].state === 'down'
        && ['Acme', 'OrgTwo', 'feature_disabled'].every((x) => facts.includes(x)) && ins[0].text.includes('1 of them isn’t working'));
    }
    const listed = wiresOf(draw((d) => d.list.machines.push(F.row(F.MINI, 'Mac mini', { online: false, workspaces: ['OrgTwo'] }))), 'Mac mini').filter((w) => w.route === 'Check-in');
    check('and the same for another machine', listed.length === 1 && listed[0].state === 'down' && JSON.stringify(listed[0].facts).includes('OrgTwo'));
    check('a host read in part says so', nodeNamed(draw((d) => { d.list.errors = [{ base_url: F.BASE, error: 'HTTP 401' }]; }), 'Corveil').lines.join() === 'Read in part');

    const two = draw((d) => { d.list.machines.push(F.row(F.MINI, 'Mac mini', { base_url: 'https://other.example.com' })); });
    check('two Corveils: one machine, a wire to each', two.nodes.filter((n) => n.name === 'Mac mini').length === 1
      && wiresOf(two, 'Mac mini').filter((w) => w.route === 'Check-in').length === 2);
    check('a peer with no address gets no wire', wiresOf(draw((d) => { d.peers.peers[1].web_url = null; }), 'Mac mini').every((w) => w.route !== 'Tailscale'));
    check('with no answer at all there is still this machine', T.graph({ peers: null, machine: null, list: null }, here({})).nodes.length === 2);
    check('the client’s route follows its address', ['localhost', '127.0.0.1', 'a.b.ts.net', 'crow.example.com'].map(T.route).join() === 'Local,Local,Tailscale,Web');
    check('an unknown node lights nothing', T.hood(draw(() => {}), 'm:nobody').length === 0);
  }

  console.log('What to do next');
  {
    const { T } = load(F.FULL);
    const first = (change, flags) => {
      const d = copy(F.FULL);
      change(d);
      return T.steps(d, here(flags || F.FULL.flags)).map((s) => s.title).join(' | ');
    };
    check('nothing when all is set', first(() => {}) === '');
    check('no Tailscale', first((d) => { d.peers.tailscale.state = 'not_installed'; }) === 'Install Tailscale');
    check('Tailscale stopped', first((d) => { d.peers.tailscale.state = 'Stopped'; }) === 'Connect Tailscale');
    check('Tailscale unreadable', first((d) => { d.peers.tailscale.error = 'no'; }) === 'Tailscale can’t be read');
    check('no other machine', first((d) => { d.peers.peers = []; }) === 'Let another machine be found');
    check('which the Tailscale switch sets up, not a command that could take another app\'s port', (() => {
      const d = JSON.parse(JSON.stringify(F.FULL));
      d.peers.peers = [];
      return T.steps(d, here(F.FULL.flags))[0].command === 'crow tailscale on';
    })());
    check('this one can’t be found', first((d) => { d.peers.this_machine.hint = 'Serve it'; }) === 'Let the others find this machine');
    check('no workspace checks in', first((d) => { d.machine.destinations = []; }) === 'No workspace checks in with Corveil');
    check('fleet off', first(() => {}, { ...F.FULL.flags, 'machines.fleet': false }) === 'See what your other machines are running');
  }

  console.log('Where it goes');
  {
    const { T } = load(F.FULL);
    const d = copy(F.FULL);
    for (let i = 0; i < 6; i++) d.peers.peers.push(F.peer('EEEE0000-0000-4000-8000-00000000000' + i, 'Extra ' + i));
    d.list.machines.push(F.row(F.MINI, 'Mac mini', { base_url: 'https://other.example.com' }));
    const g = T.graph(d, here(F.FULL.flags));
    for (const width of [300, 720, 1000, 1240, 2600]) {
      const at = T.layout(g, width);
      const boxes = Object.values(at.boxes).concat(Object.values(at.wires).map((w) => w.pill));
      const apart = (a, b) => a.x + a.w <= b.x || b.x + b.w <= a.x || a.y + a.h <= b.y || b.y + b.h <= a.y;
      check(width + ' px: nothing overlaps and all of it is inside', boxes.every((a, i) => boxes.every((b, j) => i === j || apart(a, b)))
        && boxes.every((b) => b.x >= 0 && b.y >= 0 && b.x + b.w <= at.width && b.y + b.h <= at.height));
      // Two wires of one node never cross: same order at both ends.
      const crossed = g.wires.some((a) => g.wires.some((b) => {
        if (a === b || (a.from !== b.from && a.to !== b.to)) return false;
        if (g.nodes.find((n) => n.id === a.to).col !== g.nodes.find((n) => n.id === b.to).col) return false;
        const [p, q] = [at.wires[a.id].ends, at.wires[b.id].ends];
        return (p[0][1] - q[0][1]) * (p[1][1] - q[1][1]) < 0;
      }));
      check(width + ' px: no two wires of one node cross', !crossed);
    }
    const chips = (...texts) => T.rows(texts.map((t) => ({ text: t })), 222);
    check('chips that don’t fit in one row get another', chips('1 needs you', '1 idle') === 1 && chips('1 needs you', '1 stuck', '2 working', '1 idle') === 2
      && chips('12 need you', '14 working', '11 idle') === 2 && chips() === 0);
    check('it is never narrower than it can be read, nor endless', T.layout(g, 300).width === 720 && T.layout(g, 2600).width === 1240);
  }

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
