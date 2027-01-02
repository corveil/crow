'use strict';
// Crow web UI — what the Machines page draws (trial flag `machines.map`): the
// clients, machines and Corveils, the wires between them, and where each goes
// on the map. No DOM here; machines-map.js draws it.
//
// A wire is one route that exists: this window to the Crow that serves it, this
// window to another Crow's own page over Tailscale, or a machine's check-in
// with a Corveil. Nothing is drawn for a route Crow only supposes. What isn't
// known (another machine's sessions, its load) says so.
//
// To add a kind of wire (a link between two machines, a machine lent to you):
// push it from `machinesGraph` with a `state` from MACHINE_WIRE_STATES, or a
// new row there and a `.mmap-wire.<state>` rule. `machinesLayout` places any
// wire that goes from one column to a later one.

// state → what it means, in the order the legend lists them. Each has its own
// dash in app.css, so color never says it alone.
const MACHINE_WIRE_STATES = {
  live: 'In use',
  ready: 'Ready, in a tab of its own',
  control: 'Control only, no sessions',
  waiting: 'No answer yet',
  down: 'Down',
};

const machineKey = (id) => String(id || '').toLowerCase();
const machineBase = (url) => String(url || '').trim().replace(/\/+$/, '').toLowerCase();
function machineHostOf(url) {
  try { return new URL(url).host; } catch (_) { return String(url || ''); }
}
const machinePlural = (n, one, many) => n + ' ' + (n === 1 ? one : many);

// How this page reached its crowd, by the address it was opened at.
function machinesClientRoute(hostname) {
  const host = String(hostname || '').toLowerCase();
  if (host === 'localhost' || host === '[::1]' || /^127\./.test(host)) return 'Local';
  return /\.ts\.net$/.test(host) ? 'Tailscale' : 'Web';
}

// -- sessions ---------------------------------------------------------------

// {needs, stuck, working, idle} as chips, what needs you first.
function machineSessionChips(n) {
  const chips = [];
  if (n.needs) chips.push({ tone: 'needs', text: machinePlural(n.needs, 'needs you', 'need you') });
  if (n.stuck) chips.push({ tone: 'needs', text: n.stuck + ' stuck' });
  if (n.working) chips.push({ tone: 'working', text: n.working + ' working' });
  if (n.idle) chips.push({ tone: '', text: n.idle + ' idle' });
  return chips;
}

const MACHINE_ACTIVITY = {
  needs_approval: ['needs', 'Needs you'], waiting_input: ['needs', 'Needs you'],
  working: ['working', 'Working'], idle: ['idle', 'Idle'],
};

// The stuck reasons that don't say by themselves that it waits for you: Crow
// may still be retrying a merge or a rebase, and only that machine knows.
const MACHINE_STUCK = { auto_merge_stuck: 'Merge stuck', auto_rebase_stuck: 'Rebase stuck', checks_failing: 'Checks failing' };

// What another machine's session is doing: {state, word, notes}. `activity` is
// the agent's alone, so a PR that waits for Ship or Hold while the agent is idle
// shows only in `stuck_reasons`. As in the sidebar, that comes before Working.
function machineSessionState(s) {
  const reasons = Array.isArray(s.stuck_reasons) ? s.stuck_reasons : [];
  let [state, word] = MACHINE_ACTIVITY[s.activity];
  let notes = Object.keys(MACHINE_STUCK).filter((r) => reasons.includes(r)).map((r) => MACHINE_STUCK[r]);
  if (reasons.includes('waiting_on_input')) [state, word] = MACHINE_ACTIVITY.waiting_input;
  else if (state === 'idle' && notes.length && notes[0] !== MACHINE_STUCK.checks_failing) {
    state = 'stuck';
    [word, ...notes] = notes;
  }
  return { state, word, notes };
}

// Another machine's sessions, from its rows in Corveil: {known, list, counts,
// why, partial}. `known` only when a current session was reported, finished
// ones included. An empty report can't be told from a machine that doesn't send
// its sessions, so it stays unknown, with the reason. `partial` is why more may
// be missing though some are known.
// `pending` says why Corveil's list isn't here although it is asked for.
function machineRemoteSessions(rows, list, flags, pending) {
  const unknown = (why) => ({ known: false, list: [], counts: null, why });
  if (pending) return unknown(pending);
  // A Corveil that failed gives no rows either, and may be the one that knows.
  const failed = machineListFailure(list);
  if (!rows.length) {
    if (failed && list.sessions_flag && list.sessions_flag.on) return unknown(failed);
    return unknown(list && list.sessions_flag && list.sessions_flag.on
      ? 'Corveil doesn’t list this machine, and that is where Crow reads other machines’ sessions.'
      : 'Crow reads other machines’ sessions from Corveil, while machines.identity and machines.fleet are on at both ends.');
  }
  if (!list.sessions_flag || !list.sessions_flag.on) {
    return unknown(flags['machines.fleet'] ? 'machines.fleet needs machines.identity on here too.'
      : 'Crow reads them from Corveil, while machines.fleet is on at both ends. It is off here.');
  }
  const all = new Map();
  let read = false;
  for (const r of rows) {
    if (!Array.isArray(r.sessions)) continue;
    read = true;
    for (const s of r.sessions) if (s && s.id) all.set(machineKey(s.id), s);
  }
  const bases = rows.map((r) => machineBase(r.base_url));
  const refused = (list.sessions_errors || []).find((e) => bases.includes(machineBase(e.base_url)));
  const couldntSay = 'Corveil couldn’t say' + (refused ? ': ' + refused.error : '.');
  if (!read) return unknown(couldntSay);
  const partial = refused ? couldntSay : failed;
  const open = [...all.values()].filter((s) => MACHINE_ACTIVITY[s.activity] && !/^(completed|archived)$/.test(s.status || ''));
  const current = open.filter((s) => !s.stale);
  if (!current.length && partial) return unknown(partial);
  // A current report of a finished session: it sends them, and none is open.
  if (!current.length && ![...all.values()].some((s) => !s.stale)) {
    const last = [...all.values()].map((s) => s.last_seen_at).filter(Boolean).sort().pop();
    return unknown(last ? 'The last report is from ' + machineAgo(last) + '.'
      : 'It reports none. Either none is open, or machines.fleet is off there.');
  }
  const counts = { needs: 0, stuck: 0, working: 0, idle: 0 };
  for (const s of current) counts[machineSessionState(s).state]++;
  return { known: true, list: current, counts, why: '', partial };
}

// Why part of Corveil's list is missing though `machines-list` answered: a
// gateway that failed, or a key that couldn't be read. '' when it is whole.
function machineListFailure(list) {
  const error = ((list && list.errors) || [])[0];
  if (error) return 'Corveil couldn’t be read: ' + error.error;
  return list && list.warning ? 'Corveil couldn’t be read: ' + list.warning + '.' : '';
}

function machineAgo(iso) {
  const t = relTime(iso);
  return !t ? 'an unknown time' : t === 'just now' ? t : t + ' ago';
}

// "CPU 32% · 41% memory free", or '' when there is no current sample.
function machineLoadText(row) {
  if (!row || row.online === false || /^(no_sample|stale_sample)$/.test(row.skip || '')) return '';
  const parts = [];
  if (typeof row.cpu === 'number') parts.push('CPU ' + Math.round(row.cpu * 100) + '%');
  if (typeof row.free_memory === 'number') parts.push(Math.round(row.free_memory * 100) + '% memory free');
  return parts.join(' · ');
}

// -- check-ins ----------------------------------------------------------------

// This machine's check-in with one org, from `machine-get`:
// {state, text, facts, workspaces}.
function machineOwnCheckIn(name, d) {
  const error = d.paused || (d.consecutive_failures > 0 && d.last_error) || null;
  const facts = [];
  if (d.last_ok_at) facts.push(['Last check-in', machineAgo(d.last_ok_at)]);
  if (error) facts.push(['Error', error]);
  return {
    state: error ? 'down' : d.last_ok_at ? 'control' : 'waiting',
    text: d.paused ? 'Corveil turned the check-in away, so Crow pauses between tries.'
      : error ? 'The last check-in failed. Crow keeps trying.'
      : d.last_ok_at ? name + ' tells Corveil it is up, every 30 seconds.' : 'The first check-in hasn’t been answered yet.',
    facts, workspaces: d.workspaces || [],
  };
}

// Another machine's, as Corveil lists it.
function machineListedCheckIn(name, r) {
  return {
    state: r.online ? 'control' : 'down',
    text: r.online ? name + ' checks in with Corveil.' : 'Corveil hasn’t heard from ' + name + ' for a while.',
    facts: r.last_seen_at ? [['Last check-in', machineAgo(r.last_seen_at)]] : [], workspaces: r.workspaces || [],
  };
}

// One wire for a machine's check-ins at one address. Two orgs there are two
// check-ins: the wire shows the worse one, and its details name both.
function machineCheckIns(parts) {
  if (parts.length === 1) {
    const [p] = parts;
    return { state: p.state, text: p.text, facts: p.facts.concat(p.workspaces.length ? [['Workspaces', p.workspaces.join(', ')]] : []) };
  }
  const state = ['down', 'waiting', 'control'].find((s) => parts.some((p) => p.state === s));
  const off = parts.filter((p) => p.state !== 'control').length;
  return {
    state,
    text: parts.length + ' check-ins, one for each Corveil key. ' + (off ? off + ' of them ' + (off === 1 ? 'isn’t' : 'aren’t') + ' working.' : 'All of them work.'),
    facts: parts.flatMap((p, i) => [[p.workspaces.join(', ') || 'Check-in ' + (i + 1), MACHINE_WIRE_STATES[p.state]]].concat(p.facts)),
  };
}

// -- the graph ----------------------------------------------------------------

// `data`: {peers, machine, list}, the answers of `machines-peers-get`,
// `machine-get` and `machines-list`, each null until it answered, and `errors`
// by the same keys.
// `here`: {hostname, isLocal, isApp, flags, counts}, with this crowd's own
// sessions counted as {needs, working, idle}.
// → {nodes, wires, me}. A node: {id, col, kind, name, status, tone, lines,
// chips, facts, text}. A wire: {id, from, to, route, state, text, facts}.
function machinesGraph(data, here) {
  const peers = data.peers || {};
  const list = data.list || {};
  const flags = here.flags || {};
  const pending = data.list || !flags['machines.identity'] || !flags['machines.fleet'] ? ''
    : (data.errors || {}).list ? 'Corveil’s list of your machines couldn’t be read.' : 'Still asking Corveil.';
  const self = peers.this_machine || {};
  const rows = (Array.isArray(list.machines) ? list.machines : []).filter((m) => m && m.machine_uid);
  const mine = rows.find((m) => m.this_machine);
  const meID = machineKey(self.machine_id || (data.machine || {}).machine_id || (mine || {}).machine_uid || 'this');

  const nodes = [];
  const wires = [];
  const wire = (w) => wires.push(Object.assign({ id: [w.from, w.to, w.route].join('|'), facts: [] }, w));

  const meNode = 'm:' + meID;
  const meName = self.label || (data.machine || {}).label || (mine || {}).label || 'This machine';
  nodes.push({
    id: 'client', col: 0, kind: 'client', name: here.isApp ? 'This Crow app' : 'This browser',
    status: here.isLocal ? 'On this machine' : 'On another device', tone: '', lines: [], chips: [],
    text: 'The window you are looking at. Everything in it comes from ' + meName + '.',
    facts: [['Opened at', here.hostname]],
  });

  // Each machine once, whoever knows it.
  const found = new Map([[meID, { id: meID, me: true, peer: null, rows: [] }]]);
  const at = (id) => {
    const key = machineKey(id);
    if (!found.has(key)) found.set(key, { id: key, me: false, peer: null, rows: [] });
    return found.get(key);
  };
  for (const p of peers.peers || []) if (p && p.machine_id) at(p.machine_id).peer = p;
  for (const r of rows) at(r.machine_uid).rows.push(r);

  const bases = new Map();
  const corveil = (url) => {
    const key = machineBase(url);
    if (!key) return null;
    if (!bases.has(key)) bases.set(key, { id: 'c:' + key, url: String(url), error: null });
    return bases.get(key);
  };
  const dests = ((data.machine || {}).destinations || []).filter((d) => d && d.base_url);
  for (const d of dests) corveil(d.base_url);
  for (const r of rows) corveil(r.base_url);
  for (const e of list.errors || []) { const c = corveil(e.base_url); if (c) c.error = e.error; }

  const machines = [...found.values()].map((m) => {
    const p = m.peer;
    // A machine two Corveils list is described by the one that saw it last.
    const row = m.rows.slice().sort((a, b) => String(b.last_seen_at || '').localeCompare(String(a.last_seen_at || '')))[0] || null;
    const checksIn = m.rows.some((r) => r.online === true);
    const seen = [p && p.last_seen_at, p && p.last_ok_at, row && row.last_seen_at].filter(Boolean).sort().pop();
    let status;
    let tone = 'ok';
    if (m.me) status = 'This machine';
    else if ((p && p.reachable) || checksIn) status = 'Up';
    else if (p && p.online) { status = 'On, but Crow doesn’t answer'; tone = 'warn'; }
    else { status = 'Offline' + (seen ? ', seen ' + machineAgo(seen) : ''); tone = 'off'; }
    const name = m.me ? meName : (p && p.label) || (row && row.label) || 'Unnamed machine';
    const build = (m.me ? self.build : p && p.build) || (row && row.crow_version) || '';
    const load = machineLoadText(row);
    const sessions = m.me ? { known: true, counts: here.counts, why: '' } : machineRemoteSessions(m.rows, list, flags, pending);
    const chips = sessions.known ? machineSessionChips(sessions.counts) : [{ tone: 'quiet', text: 'Sessions not known' }];
    if (!chips.length) chips.push({ tone: 'quiet', text: 'No open sessions' });
    const facts = [['Crow build', build || 'Not known']];
    const os = (p && p.os) || (row && row.os);
    if (os) facts.push(['System', os]);
    facts.push(['Load', load || (flags['machines.picker']
      ? 'Not known: no fresh sample' : 'Not known. The machines.picker trial measures it')]);
    if (row && typeof row.always_on === 'boolean') facts.push(['Stays on', row.always_on ? 'Yes' : 'No, it can sleep']);
    return {
      id: 'm:' + m.id, col: 1, kind: 'machine', me: m.me, name, status, tone,
      lines: [build ? 'Crow ' + build : 'Build not known'].concat(load ? [load] : []),
      chips, facts, sessions, url: !m.me && p && p.reachable ? p.web_url : null, found: m,
      text: m.me ? 'The Crow this window talks to. Its sessions are the ones in your sidebar.'
        : tone === 'ok' ? 'Another of your machines. Its sessions can’t be opened from this window.'
        : tone === 'warn' ? 'Tailscale reaches it, and nothing that is a Crow answers there. Crow may be stopped, or its trial off.'
        : 'Nothing has heard from it lately. It may be asleep.',
    };
  });
  const rank = { ok: 0, warn: 1, off: 2 };
  machines.sort((a, b) => (b.me - a.me) || rank[a.tone] - rank[b.tone]
    || a.name.localeCompare(b.name, 'en', { numeric: true }) || a.id.localeCompare(b.id));
  nodes.push(...machines);

  const route = machinesClientRoute(here.hostname);
  wire({
    from: 'client', to: meNode, route, state: 'live',
    text: 'Everything you see and do in this window goes this way.', facts: [['Address', here.hostname]],
  });
  for (const m of machines) {
    const p = m.found.peer;
    if (m.me || !p || !p.web_url) continue;
    const facts = [['Address', machineHostOf(p.web_url)]];
    if (p.path) facts.push(['Path', p.path === 'direct' ? 'Direct' : 'Through a relay']);
    if (p.last_ok_at) facts.push(['Last answer', machineAgo(p.last_ok_at)]);
    if (!p.reachable && p.last_error) facts.push(['Error', p.last_error]);
    wire({
      from: 'client', to: m.id, route: 'Tailscale', state: p.reachable ? 'ready' : 'down', facts,
      text: p.reachable ? 'You can open ' + m.name + '’s own page in another tab, with its own web password. ' + meName + ' checked that it answers.'
        : meName + ' can’t reach the Crow on ' + m.name + ' over Tailscale' + (p.online ? '.' : ': Tailscale says it is offline.'),
    });
  }

  for (const c of bases.values()) {
    nodes.push({
      id: c.id, col: 2, kind: 'corveil', name: 'Corveil', status: machineHostOf(c.url), tone: c.error ? 'warn' : 'ok',
      // One address can hold two orgs, each with a key of its own.
      lines: !c.error ? [] : [rows.some((r) => machineBase(r.base_url) === c.id.slice(2)) ? 'Read in part' : 'Couldn’t be read'], chips: [],
      text: 'Keeps the list of your machines and hands work to them. It carries no session traffic, and never calls a machine: each one checks in.',
      facts: [['Address', machineHostOf(c.url)]].concat(c.error ? [['Error', c.error]] : []),
    });
  }
  for (const m of machines) {
    for (const c of bases.values()) {
      const there = (x) => machineBase(x.base_url) === c.id.slice(2);
      const own = m.me ? dests.filter(there) : [];
      const parts = own.length ? own.map((d) => machineOwnCheckIn(m.name, d)) : m.found.rows.filter(there).map((r) => machineListedCheckIn(m.name, r));
      if (parts.length) wire(Object.assign({ from: m.id, to: c.id, route: 'Check-in' }, machineCheckIns(parts)));
    }
  }
  return { nodes, wires, me: meNode };
}

// What one hop from `id` (a node or a wire) lights up: a set of both kinds of id.
function machinesNeighborhood(graph, id) {
  const lit = new Set();
  for (const w of graph.wires) {
    if (w.id === id || w.from === id || w.to === id) { lit.add(w.id); lit.add(w.from); lit.add(w.to); }
  }
  if (graph.nodes.some((n) => n.id === id)) lit.add(id);
  return lit;
}

// Corveil refuses a gateway-only key for everything but check-ins and model
// requests, and says so in the error.
function machineKeyIsNarrow(list) {
  return [].concat((list && list.errors) || [], (list && list.sessions_errors) || []).some((e) => /gateway-only/i.test(e.error || ''));
}

// -- what to do next ----------------------------------------------------------

// → [{title, text, command}], the most useful first. Only what is missing.
function machinesNextSteps(data, here, graph) {
  const flags = here.flags || {};
  const peers = data.peers;
  const steps = [];
  const others = graph.nodes.filter((n) => n.kind === 'machine' && !n.me);
  if (!flags['machines.tailnet']) {
    steps.push({
      title: 'Find your other Crows on Tailscale',
      text: 'Turn this trial on here and on each other machine. Each one then shows up here by itself, with no address typed. It needs no Corveil.',
      command: 'crow flag on machines.tailnet',
    });
  } else if (peers) {
    const t = peers.tailscale || {};
    const hint = (peers.this_machine || {}).hint;
    if (t.state === 'not_installed') {
      steps.push({ title: 'Install Tailscale', text: 'Crow finds your other machines through it, and it isn’t on this one.' });
    } else if (t.error) {
      steps.push({ title: 'Tailscale can’t be read', text: t.error });
    } else if (t.state && t.state !== 'Running') {
      steps.push({ title: 'Connect Tailscale', text: 'It is installed on this machine and isn’t connected (' + t.state + ').' });
    } else if (t.state) {
      if (!(peers.peers || []).length) {
        steps.push({
          title: 'Let another machine be found',
          text: 'On that machine, set a web password (crow web-password set), give Crow its address with the command below, and turn the trial on there too (crow flag on machines.tailnet).',
          command: 'crow tailscale on',
        });
      }
      if (hint) steps.push({ title: 'Let the others find this machine', text: hint + '.' });
    }
  }
  if (!flags['machines.identity']) {
    steps.push({
      title: 'Add Corveil',
      text: 'It lists machines that aren’t on your Tailscale, and is how another machine’s sessions get here. It takes a workspace that uploads its session logs to Corveil.',
      command: 'crow flag on machines.identity',
    });
  } else if (data.machine && !(data.machine.destinations || []).length) {
    steps.push({ title: 'No workspace checks in with Corveil', text: 'Turn on session-log upload for a workspace on a Corveil gateway, in Settings → Workspaces.' });
  } else if (machineKeyIsNarrow(data.list)) {
    steps.push({
      title: 'Let Crow read your machines from Corveil',
      text: 'A workspace’s Corveil key is gateway-only. Check-ins work with it, and reading your machines and their sessions doesn’t. That takes a full-access key from a Corveil admin, in Settings → Workspaces. Every agent in that workspace can then use that key too.',
    });
  } else if (!flags['machines.fleet']) {
    steps.push({
      title: others.length ? 'See what your other machines are running' : 'Show this machine’s sessions on the others',
      text: 'Turn this trial on here and on each other machine. They then send the names and states of their sessions to Corveil, and read each other’s from there.',
      command: 'crow flag on machines.fleet',
    });
  }
  return steps;
}

// Your Tailscale machines that aren't on the map, in words.
const MACHINE_OTHER_REASON = {
  offline: 'Offline, so Crow can’t ask it', not_asked: 'Not asked yet', no_answer: 'No answer over HTTPS',
  not_crow: 'No Crow answered: it has none, or the trial is off there',
  duplicate_machine_id: 'Gives the same machine id as another machine', this_machine_id: 'Gives this machine’s own id',
};
function machinesOffMap(peers) {
  return ((peers && peers.others) || []).map((o) => ({
    name: o.node, why: (MACHINE_OTHER_REASON[o.reason] || String(o.reason || 'Not known')) + (o.error ? ': ' + o.error : ''),
  }));
}

// -- geometry -----------------------------------------------------------------

// The narrowest map that can be read. A narrower window scrolls it sideways.
const MMAP_MIN_WIDTH = 720;
const MMAP_MAX_WIDTH = 1240;
const MMAP_PILL_HEIGHT = 24;
const MMAP_PAD = 20;

// How many rows the chips wrap to in a card `w` px wide. A chip's width is
// reckoned from its text, a little wide, so the card is never too short.
function mmapChipRows(chips, w) {
  let rows = chips.length ? 1 : 0;
  let x = 0;
  for (const c of chips) {
    const chip = 14 + 6.4 * c.text.length;
    if (x && x + chip > w - 26) { rows++; x = 0; }
    x += chip + 5;
  }
  return rows;
}

function mmapNodeHeight(n, ports, w) {
  const rows = mmapChipRows(n.chips, w);
  const own = 42 + 17 * (1 + n.lines.length) + (rows ? 6 + 24 * rows : 0);
  return Math.max(own, ports * (MMAP_PILL_HEIGHT + 4) + 12);
}

// Where everything goes, for a map `width` px wide: fixed columns, clients then
// machines then Corveil, each centered on the tallest. A wire leaves its node at
// a port of its own; a node's ports are in the order of what they lead to, so
// two wires of one node never cross. Each wire runs straight into its machine's
// card, with its label there, and bends on the far side.
// → {width, height, boxes: {id: {x, y, w, h}}, wires: {id: {d, pill, points}}}
function machinesLayout(graph, width) {
  const W = Math.max(MMAP_MIN_WIDTH, Math.min(MMAP_MAX_WIDTH, Math.floor(width)));
  const k = Math.min(1, (W - MMAP_MIN_WIDTH) / (1140 - MMAP_MIN_WIDTH));
  const mix = (a, b) => Math.round(a + (b - a) * k);
  const side = mix(122, 190);
  const card = mix(222, 290);
  const pillW = mix(80, 92);
  const gap = mix(14, 30);
  const withCorveil = graph.nodes.some((n) => n.col === 2);
  const x = [MMAP_PAD, withCorveil ? Math.round((W - card) / 2) : Math.round(W * 0.56), W - MMAP_PAD - side];
  const w = [side, card, side];

  const cols = [0, 1, 2].map((c) => graph.nodes.filter((n) => n.col === c));
  const space = [40, 18, 40];
  const ends = (id, key) => graph.wires.filter((e) => e[key] === id);
  const heights = new Map(graph.nodes.map((n) =>
    [n.id, mmapNodeHeight(n, n.col === 1 ? Math.max(ends(n.id, 'from').length, ends(n.id, 'to').length) : 0, w[n.col])]));
  const tall = cols.map((ns, c) => ns.reduce((sum, n) => sum + heights.get(n.id), 0) + Math.max(0, ns.length - 1) * space[c]);
  const height = Math.max(...tall) + 2 * MMAP_PAD;
  const boxes = {};
  cols.forEach((ns, c) => {
    let y = Math.round((height - tall[c]) / 2);
    for (const n of ns) {
      boxes[n.id] = { x: x[c], y, w: w[c], h: heights.get(n.id) };
      y += heights.get(n.id) + space[c];
    }
  });

  const middle = (id) => boxes[id].y + boxes[id].h / 2;
  const port = (e, key) => {
    const id = e[key];
    const far = key === 'from' ? 'to' : 'from';
    const all = ends(id, key).slice().sort((a, b) => middle(a[far]) - middle(b[far]) || graph.wires.indexOf(a) - graph.wires.indexOf(b));
    const isCard = graph.nodes.find((n) => n.id === id).col === 1;
    const pitch = Math.min(isCard ? MMAP_PILL_HEIGHT + 4 : 14, (boxes[id].h - 16) / Math.max(1, all.length - 1));
    return middle(id) + (all.indexOf(e) - (all.length - 1) / 2) * pitch;
  };
  const wires = {};
  const r1 = (n) => Math.round(n * 10) / 10;
  for (const e of graph.wires) {
    const a = boxes[e.from];
    const b = boxes[e.to];
    const y0 = r1(port(e, 'from'));
    const y1 = r1(port(e, 'to'));
    const x0 = a.x + a.w;
    const x1 = b.x;
    // The label sits by the machine: before it, or after it on the way out.
    const before = graph.nodes.find((n) => n.id === e.to).col === 1;
    const px = before ? x1 - gap - pillW : x0 + gap;
    const from = before ? x0 : px + pillW;
    const to = before ? px : x1;
    const bend = r1((to - from) / 2);
    const curve = 'C' + [r1(from + bend), y0, r1(to - bend), y1, to, y1].join(' ');
    wires[e.id] = {
      // Broken at the label, or a dimmed one would look struck through.
      d: before ? 'M' + x0 + ' ' + y0 + curve + 'M' + (px + pillW) + ' ' + y1 + 'H' + x1
        : 'M' + x0 + ' ' + y0 + 'H' + px + 'M' + from + ' ' + y0 + curve,
      pill: { x: px, y: r1((before ? y1 : y0) - MMAP_PILL_HEIGHT / 2), w: pillW, h: MMAP_PILL_HEIGHT },
      ends: [[x0, y0], [x1, y1]],
    };
  }
  return { width: W, height, boxes, wires };
}
