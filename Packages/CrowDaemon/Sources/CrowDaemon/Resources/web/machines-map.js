'use strict';
// Crow web UI — the Machines page, #/machines (trial flag `machines.map`).
//
// One look at what is attached, what is down and where there is room: this
// window, your machines and Corveil, with a wire per route and the sessions on
// each machine, as a map or, on a phone, a list. machines-graph.js decides
// what there is and where it goes; this file reads the data and draws it.
//
// It only shows. The tailnet peers come from `machines-peers-get`, this
// machine's check-ins from `machine-get`, both cheap to ask. `machines-list`
// asks Corveil itself, so it is called only while a flag that talks to Corveil
// is on, and at most once a minute. This crowd's own sessions are the
// sidebar's.

const MACHINES_MAP_FLAG_KEY = 'machines.map';
const MACHINES_VIEW_KEY = 'crow.machines.view';
// The flags whose trial already has this crowd talking to Corveil about machines.
const MACHINES_CORVEIL_FLAGS = ['machines.identity', 'machines.fleet', 'machines.dispatch', 'machines.picker'];
const MACHINES_LIST_EVERY_MS = 60 * 1000;
// The details list this many sessions; the sidebar has the rest.
const MACHINES_SESSIONS_SHOWN = 12;

let machinesMapOn = false;
let machinesFlags = {};
let machinesPage = null; // the page's node, kept so a poll redraws it in place
let machinesSel; // the node or wire the details describe; undefined: the view's own default
let machinesHot = null; // the one under the pointer or the keyboard
let machinesBusy = false; // while Check now waits for its answers
let machinesChecks = 0;
let machinesListAt = 0;
let machinesStale = false; // a flag changed since the last read
const machinesTurns = { peers: 0, machine: 0, list: 0 }; // per read, so a slow answer never replaces a newer one
let machinesGraphNow = null;

function machinesOnFlags(flags) {
  const before = machinesFlags;
  machinesFlags = flags || {};
  // What Corveil was asked for depends on these: an older list is no answer now.
  if (MACHINES_CORVEIL_FLAGS.some((k) => before[k] !== machinesFlags[k])) {
    machinesListAt = 0;
    machinesTurns.list++;
    if (boardData.machines) {
      boardData.machines.list = null;
      delete boardData.machines.errors.list;
      machinesStale = true;
    }
  }
  machinesMapOn = machinesFlags[MACHINES_MAP_FLAG_KEY] === true;
}

// Whether the sidebar has the pill.
function machinesOffered() { return machinesMapOn || selectedBoard === 'machines'; }

// The sessions or the flags may have moved (sidebar.js).
function machinesOnSessions() {
  if (selectedBoard !== 'machines') return;
  // Opened by its address before any flag was known, or a flag changed.
  if (machinesMapOn && (!boardData.machines || machinesStale)) refreshMachines();
  renderBoard();
}

// The sign-in is over (clearPageDataOnExpiry): keep nothing of what was shown,
// and drop any answer still on its way.
function clearMachinesData() {
  for (const key of Object.keys(machinesTurns)) machinesTurns[key]++;
  machinesPage = machinesGraphNow = machinesHot = null;
  machinesSel = undefined;
  machinesListAt = 0;
  machinesBusy = false;
}

// -- reading ------------------------------------------------------------------

async function refreshMachines(force) {
  if (!machinesMapOn) return;
  machinesStale = false;
  const data = boardData.machines = boardData.machines || { peers: null, machine: null, list: null, errors: {} };
  const show = () => { if (selectedBoard === 'machines') renderBoard(); };
  // A failed read keeps the last answer, and says that it failed.
  const read = async (key, method, params) => {
    const turn = ++machinesTurns[key];
    let answer = null;
    let error = null;
    try { answer = await rpc(method, params || {}); } catch (e) { error = (e && e.message) || String(e); }
    if (turn !== machinesTurns[key]) return;
    if (error === null) {
      data[key] = answer;
      delete data.errors[key];
    } else data.errors[key] = error;
    show();
  };
  const check = force ? ++machinesChecks : 0;
  if (force) {
    machinesBusy = true;
    show();
  }
  const reads = [read('peers', 'machines-peers-get', force ? { refresh: true } : {}), read('machine', 'machine-get')];
  if (!MACHINES_CORVEIL_FLAGS.some((k) => machinesFlags[k])) {
    machinesTurns.list++;
    data.list = null;
    delete data.errors.list;
  } else if (force || Date.now() - machinesListAt > MACHINES_LIST_EVERY_MS) {
    machinesListAt = Date.now();
    reads.push(read('list', 'machines-list', { sessions: true }));
  }
  await Promise.all(reads);
  if (!force || check !== machinesChecks) return;
  machinesBusy = false;
  show();
}

// This crowd's open sessions, counted as the sidebar groups them.
function machinesLocalSections() { return openSessionSections(sessions, Date.now()); }
function machinesLocalCounts() {
  const now = Date.now();
  const counts = { needs: 0, working: 0, idle: 0 };
  for (const { title, rows } of machinesLocalSections()) {
    for (const s of rows) {
      if (title === NEEDS_TITLE) counts.needs++;
      else if (title === WORKING_TITLE && isRunning(s, now)) counts.working++;
      else counts.idle++;
    }
  }
  return counts;
}

function machinesHere() {
  return {
    hostname: location.hostname, isLocal: uiConfig.isLocal === true, isApp: typeof inTauri === 'function' && inTauri(),
    flags: machinesFlags, counts: machinesLocalCounts(),
  };
}

// -- drawing ------------------------------------------------------------------

const MMAP_SVG = 'http://www.w3.org/2000/svg';
function mmapSVG(tag, className, attributes) {
  const node = document.createElementNS(MMAP_SVG, tag);
  node.setAttribute('class', className);
  for (const [name, value] of Object.entries(attributes || {})) node.setAttribute(name, String(value));
  return node;
}

// A short piece of a wire, for the legend and the list: the same dash as on the map.
function mmapSample(state) {
  const svg = mmapSVG('svg', 'mmap-sample', { viewBox: '0 0 30 8', width: 30, height: 8, 'aria-hidden': 'true' });
  svg.appendChild(mmapSVG('path', 'mmap-wire ' + state, { d: 'M1 4H29' }));
  return svg;
}

function mmapPlace(node, box) {
  node.style.left = box.x + 'px';
  node.style.top = box.y + 'px';
  node.style.width = box.w + 'px';
  node.style.height = box.h + 'px';
  return node;
}

function mmapCard(n) {
  const card = el('button', 'mmap-node ' + n.kind + (n.tone ? ' ' + n.tone : ''));
  card.type = 'button';
  card.dataset.map = n.id;
  card.appendChild(el('span', 'mmap-name', n.name));
  card.appendChild(el('span', 'mmap-line', n.status));
  for (const line of n.lines) card.appendChild(el('span', 'mmap-line', line));
  if (n.chips.length) {
    const chips = el('span', 'mmap-chips');
    for (const c of n.chips) chips.appendChild(el('span', 'mmap-chip' + (c.tone ? ' ' + c.tone : ''), c.text));
    card.appendChild(chips);
  }
  return card;
}

const mmapName = (graph, id) => (graph.nodes.find((n) => n.id === id) || {}).name || '';
const mmapWireName = (graph, w) => mmapName(graph, w.from) + ' to ' + mmapName(graph, w.to);

function mmapMap(graph, width) {
  const at = machinesLayout(graph, width);
  const scroll = el('div', 'mmap-scroll');
  const map = el('div', 'mmap');
  map.setAttribute('role', 'group');
  map.setAttribute('aria-label', 'Map of your machines');
  map.style.width = at.width + 'px';
  map.style.height = at.height + 'px';
  const svg = mmapSVG('svg', 'mmap-wires', { width: at.width, height: at.height, 'aria-hidden': 'true' });
  // What is in use is drawn last, over the others.
  const order = ['down', 'waiting', 'ready', 'control', 'live'];
  for (const w of graph.wires.slice().sort((a, b) => order.indexOf(a.state) - order.indexOf(b.state))) {
    const path = mmapSVG('path', 'mmap-wire ' + w.state, { d: at.wires[w.id].d });
    path.dataset.lit = w.id;
    svg.appendChild(path);
  }
  map.appendChild(svg);
  // Each machine after the wires that lead to it, so Tab follows the picture.
  const pill = (w) => {
    const b = el('button', 'mmap-pill ' + w.state, (w.state === 'down' ? '✕ ' : '') + w.route);
    b.type = 'button';
    b.dataset.map = w.id;
    b.setAttribute('aria-label', mmapWireName(graph, w) + ', ' + w.route + ': ' + MACHINE_WIRE_STATES[w.state]);
    return mmapPlace(b, at.wires[w.id].pill);
  };
  for (const n of graph.nodes) {
    for (const w of graph.wires) if (w.to === n.id && n.col === 1) map.appendChild(pill(w));
    map.appendChild(mmapPlace(mmapCard(n), at.boxes[n.id]));
    for (const w of graph.wires) if (w.from === n.id && n.col === 1) map.appendChild(pill(w));
  }
  scroll.appendChild(map);
  return scroll;
}

function mmapLegend(graph) {
  const legend = el('div', 'mmap-legend');
  for (const [state, words] of Object.entries(MACHINE_WIRE_STATES)) {
    if (!graph.wires.some((w) => w.state === state)) continue;
    const item = el('span', 'mmap-key');
    item.appendChild(mmapSample(state));
    item.appendChild(el('span', null, words));
    legend.appendChild(item);
  }
  return legend;
}

// The list: a card per node, a machine's wires on it, and its details in place when
// it is open, since a phone has no room for a panel beside the thing it describes.
function mmapList(graph, sel) {
  const list = el('div', 'mmap-list');
  const titles = ['You are here', 'Machines', 'Corveil'];
  titles.forEach((title, col) => {
    const nodes = graph.nodes.filter((n) => n.col === col);
    if (!nodes.length) return;
    const head = el('div', 'group-head');
    head.appendChild(el('span', 'group-title', title));
    if (col === 1) head.appendChild(el('span', 'group-count', String(nodes.length)));
    list.appendChild(head);
    for (const n of nodes) {
      const item = el('div', 'mmap-item');
      const card = mmapCard(n);
      card.setAttribute('aria-expanded', String(sel === n.id));
      // Every wire has a machine at one end, so the machines' cards show them all.
      for (const w of n.kind === 'machine' ? graph.wires : []) {
        if (w.from !== n.id && w.to !== n.id) continue;
        const line = el('span', 'mmap-route');
        line.appendChild(mmapSample(w.state));
        line.appendChild(el('span', null, w.route + ': ' + MACHINE_WIRE_STATES[w.state].toLowerCase()));
        card.appendChild(line);
      }
      item.appendChild(card);
      if (sel === n.id) item.appendChild(mmapDetail(graph, n.id, true));
      list.appendChild(item);
    }
  });
  return list;
}

function mmapFacts(facts) {
  const dl = el('dl', 'mmap-facts');
  for (const [k, v] of facts) {
    dl.appendChild(el('dt', null, k));
    dl.appendChild(el('dd', null, v));
  }
  return dl;
}

// Opens a session by its address alone. A handler would stay with the row when
// a redraw gives it another session's name (dom-morph.js).
function mmapSessionLink(s) {
  const a = el('a', 'mmap-session-link', s.name);
  a.href = '#/sessions/' + encodeURIComponent(s.id);
  return a;
}

// This crowd's sessions link to themselves; another machine's only to their
// ticket and PR.
function mmapSessions(n) {
  const box = el('div', 'mmap-sessions');
  if (!n.sessions.known) {
    box.appendChild(el('div', 'mmap-sub', 'Sessions: not known'));
    box.appendChild(el('p', 'mmap-note', n.sessions.why));
    return box;
  }
  const row = (name, state, links) => {
    const line = el('div', 'mmap-session');
    line.appendChild(name);
    line.appendChild(state);
    for (const l of links) line.appendChild(l);
    return line;
  };
  let rows;
  if (n.me) {
    const now = Date.now();
    rows = machinesLocalSections().flatMap(({ rows: list }) => list.filter((s) => isRunning(s, now)).concat(list.filter((s) => !isRunning(s, now))))
      .map((s) => row(mmapSessionLink(s), sessionStateBadge(s), []));
  } else {
    const order = ['needs', 'stuck', 'working', 'idle'];
    rows = n.sessions.list.map((s) => ({ s, at: machineSessionState(s) })).sort((a, b) => order.indexOf(a.at.state) - order.indexOf(b.at.state))
      .map(({ s, at }) => row(el('span', 'mmap-session-name', s.name || 'Unnamed session'),
        el('span', 'mmap-chip ' + (at.state === 'stuck' ? 'needs' : at.state), at.word),
        [...at.notes.map((note) => el('span', 'mmap-note', note)), s.ticket_url && linkChip('Ticket', s.ticket_url, 'ticket'), s.pr_url && linkChip('PR', s.pr_url, 'pr')].filter(Boolean)));
  }
  box.appendChild(el('div', 'mmap-sub', rows.length ? 'Sessions' : 'No open sessions'));
  for (const r of rows.slice(0, MACHINES_SESSIONS_SHOWN)) box.appendChild(r);
  const more = rows.length - MACHINES_SESSIONS_SHOWN;
  if (more > 0) box.appendChild(el('p', 'mmap-note', 'And ' + more + ' more' + (n.me ? ', in the sidebar.' : '.')));
  if (n.sessions.partial) box.appendChild(el('p', 'mmap-note', n.sessions.partial + (/\.$/.test(n.sessions.partial) ? '' : '.') + ' It may have more.'));
  if (!n.me) box.appendChild(el('p', 'mmap-note', 'As it last told Corveil, for the workspaces that upload session logs. It may have others.'));
  return box;
}

function mmapDetail(graph, id, inList) {
  const box = el('section', 'mmap-detail');
  const main = el('div', 'mmap-detail-main');
  const w = graph.wires.find((x) => x.id === id);
  if (w) {
    main.appendChild(el('h3', null, mmapWireName(graph, w)));
    main.appendChild(el('p', null, w.text));
    box.appendChild(main);
    box.appendChild(mmapFacts([['Route', w.route], ['State', MACHINE_WIRE_STATES[w.state]]].concat(w.facts)));
  } else {
    const n = graph.nodes.find((x) => x.id === id);
    if (!inList) main.appendChild(el('h3', null, n.name));
    main.appendChild(el('p', null, n.text));
    if (/^https:\/\//i.test(n.url || '')) {
      const open = el('a', 'action-btn mmap-open', 'Open its Crow');
      open.href = n.url;
      open.target = '_blank';
      open.rel = 'noopener noreferrer';
      main.appendChild(open);
    }
    box.appendChild(main);
    const facts = n.facts.slice();
    if (inList && n.kind === 'machine') {
      for (const e of graph.wires) if (e.from === n.id || e.to === n.id) facts.push(...e.facts.map(([k, v]) => [e.route + ': ' + k.toLowerCase(), v]));
    }
    box.appendChild(mmapFacts(facts));
    if (n.kind === 'machine') box.appendChild(mmapSessions(n));
  }
  if (!inList) {
    box.setAttribute('aria-live', 'polite');
    box.setAttribute('aria-label', 'Details');
  }
  return box;
}

function mmapSummary(graph) {
  const machines = graph.nodes.filter((n) => n.kind === 'machine');
  const sum = { needs: 0, stuck: 0, working: 0 };
  for (const m of machines) if (m.sessions.known) for (const k of Object.keys(sum)) sum[k] += m.sessions.counts[k] || 0;
  const unknown = machines.filter((m) => !m.sessions.known).length;
  const up = machines.filter((m) => m.tone === 'ok').length;
  return [
    machines.length === 1 ? '1 machine' : up + ' of ' + machines.length + ' machines up',
    sum.working + ' working', machinePlural(sum.needs, 'needs you', 'need you'),
    ...(sum.stuck ? [sum.stuck + ' stuck'] : []),
  ].join(' · ') + (unknown ? ' (not counting ' + machinePlural(unknown, 'machine', 'machines') + ' whose sessions aren’t known)' : '');
}

function mmapNext(steps) {
  const box = el('section', 'mmap-next');
  box.appendChild(el('h3', null, 'What to do next'));
  for (const s of steps) {
    const step = el('div', 'mmap-step');
    step.appendChild(el('div', 'mmap-sub', s.title));
    step.appendChild(el('p', 'mmap-note', s.text));
    if (s.command) step.appendChild(el('code', 'mmap-command', s.command));
    box.appendChild(step);
  }
  if (steps.some((s) => /^crow flag /.test(s.command || ''))) {
    const trials = el('a', 'action-btn', 'Open Trials in Settings');
    trials.href = '#/settings/experimental';
    box.appendChild(trials);
  }
  return box;
}

// The room the page has. Zero where nothing is laid out (tests).
function machinesRoom(root) {
  const style = getComputedStyle(root);
  const room = root.clientWidth - (parseFloat(style.paddingLeft) || 0) - (parseFloat(style.paddingRight) || 0);
  return room > 0 ? room : window.innerWidth || 1024;
}

// Map or list: what you chose in this browser, else the list on a phone.
function machinesView(room) {
  let chosen = null;
  try { chosen = localStorage.getItem(MACHINES_VIEW_KEY); } catch (_) { /* no storage: the default */ }
  return chosen === 'map' || chosen === 'list' ? chosen : room < 640 ? 'list' : 'map';
}

function buildMachinesPage(page, root) {
  const head = el('div', 'board-head');
  head.appendChild(el('div', 'board-title', 'Machines'));
  page.appendChild(head);
  if (!machinesMapOn) {
    page.appendChild(el('div', 'board-empty', sessionsLoaded ? 'This page is a trial, and it is off. Turn it on with crow flag on ' + MACHINES_MAP_FLAG_KEY + '.' : 'Loading…'));
    return;
  }
  const room = machinesRoom(root);
  const view = machinesView(room);
  const choose = el('div', 'mmap-views');
  choose.setAttribute('role', 'group');
  choose.setAttribute('aria-label', 'Map or list');
  for (const [key, label] of [['map', 'Map'], ['list', 'List']]) {
    const b = el('button', 'action-btn' + (view === key ? ' active' : ''), label);
    b.type = 'button';
    b.dataset.view = key;
    b.setAttribute('aria-pressed', String(view === key));
    choose.appendChild(b);
  }
  head.appendChild(choose);
  const again = el('button', 'action-btn', machinesBusy ? 'Checking…' : 'Check now');
  again.type = 'button';
  again.dataset.refresh = '1';
  again.disabled = machinesBusy;
  head.appendChild(again);

  const data = boardData.machines || {};
  const errors = data.errors || {};
  if (!data.peers && !data.machine && !errors.peers && !errors.machine) {
    page.appendChild(el('div', 'board-empty', 'Loading…'));
    return;
  }
  const here = machinesHere();
  const graph = machinesGraphNow = machinesGraph(data, here);
  page.appendChild(el('p', 'mmap-summary', mmapSummary(graph)));
  for (const [key, what] of [['peers', 'Your Tailscale machines'], ['machine', 'This machine’s check-ins'], ['list', 'Corveil’s list of your machines']]) {
    if (errors[key]) page.appendChild(el('p', 'mmap-error', what + ' couldn’t be read: ' + errors[key]));
  }
  if ((data.list || {}).warning) page.appendChild(el('p', 'mmap-error', data.list.warning[0].toUpperCase() + data.list.warning.slice(1) + '.'));

  const there = (id) => graph.nodes.some((n) => n.id === id) || graph.wires.some((w) => w.id === id);
  if (view === 'map') {
    const sel = machinesSel && there(machinesSel) ? machinesSel : graph.me;
    page.appendChild(mmapMap(graph, room));
    page.appendChild(mmapDetail(graph, sel, false));
    for (const b of page.querySelectorAll('.mmap [data-map]')) b.setAttribute('aria-pressed', String(b.dataset.map === sel));
    page.appendChild(mmapLegend(graph));
  } else {
    page.appendChild(mmapList(graph, machinesSel));
  }

  const off = machinesOffMap(data.peers);
  if (off.length) {
    const more = el('details', 'mmap-off');
    more.appendChild(el('summary', null, machinePlural(off.length, 'Tailscale machine isn’t', 'Tailscale machines aren’t') + ' shown here'));
    more.appendChild(mmapFacts(off.map((o) => [o.name, o.why])));
    page.appendChild(more);
  }
  const steps = machinesNextSteps(data, here, graph);
  if (steps.length) page.appendChild(mmapNext(steps));
}

// Lights one hop from what the pointer or the keyboard is on, and dims the rest.
function machinesLight(page) {
  const map = page.querySelector('.mmap');
  if (!map) return;
  const graph = machinesGraphNow;
  const lit = machinesHot && graph ? machinesNeighborhood(graph, machinesHot) : new Set();
  map.classList.toggle('dim', lit.size > 0);
  for (const n of map.querySelectorAll('[data-map], [data-lit]')) n.classList.toggle('hit', lit.has(n.dataset.map || n.dataset.lit));
}

// One set of handlers, on the page's own node: a redraw keeps the cards, and
// what they stand for is read from them at the time (dom-morph.js).
function machinesListen(page) {
  page.addEventListener('click', (e) => {
    const view = e.target.closest('[data-view]');
    if (view) {
      try { localStorage.setItem(MACHINES_VIEW_KEY, view.dataset.view); } catch (_) { /* this visit only, then */ }
      machinesHot = null;
      renderBoard();
      return;
    }
    if (e.target.closest('[data-refresh]')) { refreshMachines(true); return; }
    const on = e.target.closest('[data-map]');
    if (!on) return;
    const inList = !!on.closest('.mmap-list');
    machinesSel = inList && machinesSel === on.dataset.map ? null : on.dataset.map;
    renderBoard();
  });
  const light = (id) => {
    if (machinesHot === id) return;
    machinesHot = id;
    machinesLight(page);
  };
  const over = (e) => { const on = e.target.closest('.mmap [data-map]'); return on ? on.dataset.map : null; };
  // A touch has no hover to end it.
  page.addEventListener('pointerover', (e) => { if (e.pointerType !== 'touch') light(over(e)); });
  page.addEventListener('pointerleave', () => light(null));
  page.addEventListener('focusin', (e) => { if (e.target.matches(':focus-visible')) light(over(e)); });
  // Clicking another card moves the focus after the pointer has lit that one.
  page.addEventListener('focusout', (e) => { if (machinesHot && over(e) === machinesHot) light(null); });
}

// Redrawn on every poll, in place: focus, scrolling and an open "not shown"
// list stay as they are.
function renderMachinesBoard(root) {
  if (!machinesPage) {
    machinesPage = el('div', 'mmap-page');
    machinesListen(machinesPage);
    if (typeof ResizeObserver === 'function') {
      let width = 0;
      new ResizeObserver(() => {
        if (selectedBoard !== 'machines' || width === root.clientWidth) return;
        width = root.clientWidth;
        renderBoard();
      }).observe(root);
    }
  }
  if (machinesPage.parentNode !== root || root.childNodes.length !== 1) root.replaceChildren(machinesPage);
  const fresh = el('div', 'mmap-page');
  buildMachinesPage(fresh, root);
  machinesLight(fresh);
  domMorphChildren(machinesPage, fresh);
}
