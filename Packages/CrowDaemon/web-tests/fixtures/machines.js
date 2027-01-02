'use strict';
// Made-up answers for the Machines page (machines-map.js): a laptop that serves
// the page, a Mac mini that is up, a Linux box that Tailscale reaches and whose
// Crow doesn't answer, a studio that only Corveil knows and is offline.
const ME = '6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F';
const MINI = 'BBBB0000-0000-4000-8000-0000000000B1';
const BOX = 'CCCC0000-0000-4000-8000-0000000000C1';
const STUDIO = 'DDDD0000-0000-4000-8000-0000000000D1';
const BASE = 'https://corveil.example.com';
const ago = (minutes) => new Date(Date.now() - minutes * 60000).toISOString();

const SESSIONS = [
  { id: '00000000-0000-0000-0000-000000000000', name: 'Manager', kind: 'manager', status: 'active', is_primary_manager: true },
  { id: 'S1', name: 'warehouse-inventory-api-51-retry-the-nightly-supplier-import', kind: 'work', status: 'active', activity: 'working' },
  { id: 'S2', name: 'paginate-orders', kind: 'work', status: 'active', activity: 'working' },
  { id: 'S3', name: 'dry-run-flag', kind: 'work', status: 'active',
    needs_you: [{ kind: 'merge_blocked', message: 'The merge is blocked' }] },
  { id: 'S4', name: 'old-idea', kind: 'work', status: 'active' },
  { id: 'S5', name: 'shipped', kind: 'work', status: 'completed' },
];

const thisMachine = (over) => Object.assign({ machine_id: ME, label: 'Laptop', build: '1.2.3+abc1234', protocol: 1,
  node: 'laptop', web_url: 'https://laptop.example.ts.net', hint: null }, over);
const peer = (id, label, over) => Object.assign({ machine_id: id, label, build: '1.2.3+abc1234', protocol: 1,
  web_url: 'https://' + label.toLowerCase().replace(/\W+/g, '-') + '.example.ts.net', node: label.toLowerCase(), node_id: 'n' + label,
  os: 'macOS', owner: 'you@example.com', online: true, reachable: true, path: 'direct', last_seen_at: null, last_ok_at: ago(0.5), last_error: null }, over);
const row = (uid, label, over) => Object.assign({ base_url: BASE, id: 'r' + label, machine_uid: uid, label, os: 'macOS 26.2.0',
  crow_version: '1.2.3+abc1234', always_on: true, online: true, last_seen_at: ago(0.5), workspaces: ['Acme'], agent_kinds: [],
  this_machine: false, cpu: 0.18, free_memory: 0.61, skip: null, sessions: [] }, over);
const session = (id, name, activity, over) => Object.assign({ id, name, activity, status: 'active', stale: false, last_seen_at: ago(1) }, over);

// Nothing turned on but the page.
const ALONE = {
  flags: { 'machines.map': true },
  peers: { version: 1, flag: { key: 'machines.tailnet', on: false }, tailscale: { state: null, error: null, checked_at: null },
    this_machine: thisMachine({ node: null, web_url: null }), peers: [], others: [] },
  machine: { machine_id: ME, label: 'Laptop', destinations: [], fleet: { destinations: [] } },
  list: null,
};
// Everything on.
const FULL = {
  flags: { 'machines.map': true, 'machines.tailnet': true, 'machines.identity': true, 'machines.fleet': true, 'machines.picker': true },
  peers: { version: 1, flag: { key: 'machines.tailnet', on: true }, tailscale: { state: 'Running', error: null, checked_at: ago(0.5) },
    this_machine: thisMachine(),
    peers: [peer(BOX, 'Linux box in the closet', { os: 'linux', build: '1.1.0+def5678', reachable: false, path: null, last_ok_at: ago(180), last_error: 'timed out' }),
      peer(MINI, 'Mac mini')],
    others: [{ node: 'nas', os: 'linux', online: true, reason: 'not_crow', error: null },
      { node: 'old-laptop', os: 'macOS', online: false, reason: 'offline', error: null }] },
  machine: { machine_id: ME, label: 'Laptop', fleet: { destinations: [] },
    destinations: [{ base_url: BASE, workspaces: ['Acme'], last_ok_at: ago(0.3), last_error: null, consecutive_failures: 0, paused: null }] },
  list: { errors: [], sessions_flag: { key: 'machines.fleet', on: true }, sessions_errors: [], machines: [
    row(ME, 'Laptop', { this_machine: true, always_on: false, cpu: 0.72, free_memory: 0.2 }),
    row(MINI, 'Mac mini', { sessions: [
      session('R1', 'nightly-import', 'working', { pr_url: 'https://github.com/acme/api/pull/12', ticket_url: 'javascript:alert(1)' }),
      session('R2', 'refund-flow', 'needs_approval'), session('R3', 'count-stock', 'working'), session('R4', 'gone', 'done'),
      session('R5', 'rename-field', 'idle', { stuck_reasons: ['auto_merge_stuck'] }), session('R6', 'tidy-docs', 'idle')] }),
    row(STUDIO, 'Studio', { online: false, last_seen_at: ago(60 * 50), cpu: 0.1, sessions: [session('R9', 'left-open', 'working', { stale: true, last_seen_at: ago(60 * 50) })] }),
  ] },
};

// What a fake crowd answers for `scene`.
function answers(scene) {
  return {
    'list-sessions': { sessions: SESSIONS, flags: scene.flags },
    'list-sessions-live': { sessions: {} },
    'machines-peers-get': scene.peers, 'machine-get': scene.machine, 'machines-list': scene.list,
  };
}
module.exports = { ME, MINI, BOX, STUDIO, BASE, SESSIONS, ALONE, FULL, answers, ago, peer, row, session };
