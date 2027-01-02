'use strict';
const path = require('path');
const { findChrome, launch } = require('./browser');

// crow#1979: what the session view looks like once it is laid out, in a real
// Chrome (browser.js), since jsdom has no layout. For a Claude and a Codex
// session with invented work, at desktop and phone size:
//   - an opened diff or command pushes the rows after it down, alone and
//     inside a group, and nothing in the log covers its neighbor;
//   - the message box stays at least 200 px wide during a question and an
//     approval at 390 px, and every control stays on the screen;
//   - the model switcher's menu keeps every control on the screen;
//   - Fix Checks says on screen, not in the hidden terminal, that it was sent,
//     is held, was refused or failed, with the reason;
//   - the Scorecard's Pipeline and Evals cards (crow#1982), every table open,
//     fit a phone with no sideways scroll and no number cut off;
//   - New (crow#1988), with a request, a Manager, an issue link, a pull request
//     link, dictation and a failed start, and its model menu: every control on the screen,
//     and none covering another;
//   - the release card (crow#2017) stays on screen while an SDK session's log
//     scrolls and above a terminal, fits both widths, leaves the session most
//     of the screen, and can be read in both themes and worked by keyboard;
//   - Settings slides in when it opens and then holds still: a click in its
//     menu moves neither the window nor the menu.
//
// Needs a Chrome. Without one it is skipped, except in CI, where that fails.
// CROW_WEB_TEST_SHOTS=<dir> also saves a screenshot of each state.
const SHOTS = process.env.CROW_WEB_TEST_SHOTS || null;
const DESKTOP = { width: 1280, height: 800 };
const PHONE = { width: 390, height: 844, touch: true };
const SESSION = '5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21';

let failed = 0;
function check(name, ok, detail) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name + (detail ? '\n       ' + detail : '')); }
}

// ---------------------------------------------------------------------------
// An invented session: a running turn with edits and commands between replies.
// ---------------------------------------------------------------------------
const CAPABILITIES = {
  claude: require('../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/capabilities-claude.json'),
  codex: require('../../CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/capabilities-codex.json'),
};
const TURN = 'turn:demo:1';
const AT = '2026-12-26T15:00:00.000Z';

function numbered(events) {
  return events.map(([type, payload], i) => ({ v: 1, session_id: SESSION, session_seq: i + 1, at: AT, type, payload }));
}
const item = (id, fields) => ['item.upserted', Object.assign({ item_id: 'item:demo:' + id, turn_id: TURN,
  status: 'completed', started_at: AT, completed_at: AT }, fields)];
const reply = (id, text) => item(id, { kind: 'assistant_message', text });

const OLD_LINES = Array.from({ length: 14 }, (_, i) => `  retry(${i}, { delay: ${i * 100} });`);
const NEW_LINES = OLD_LINES.map((l) => l.replace('delay', 'backoff'));
const OUTPUT = Array.from({ length: 16 }, (_, i) => `ok   test ${i + 1}: retries after ${i * 100} ms`).join('\n');

function edit(harness, id, file) {
  const input = harness === 'codex' ? { file_path: '/work/acme-api/' + file, kind: 'update' }
    : { file_path: '/work/acme-api/' + file, old_string: OLD_LINES.join('\n'), new_string: NEW_LINES.join('\n') };
  const hunk = { old_start: 1, old_lines: 14, new_start: 1, new_lines: 14,
    lines: OLD_LINES.map((l) => '-' + l).concat(NEW_LINES.map((l) => '+' + l)) };
  return item(id, { kind: 'tool_call', tool_name: harness === 'codex' ? 'apply_patch' : 'Edit', tool_kind: 'file_change',
    input, output_text: 'Updated.', is_error: false,
    result: { type: 'file_change', change: 'update', file_path: '/work/acme-api/' + file, hunks: [hunk] } });
}
function command(harness, id, text) {
  return item(id, { kind: 'tool_call', tool_name: harness === 'codex' ? 'shell' : 'Bash', tool_kind: 'command',
    input: { command: text }, output_text: OUTPUT, is_error: false, result: { type: 'command', exit_code: 0 } });
}

function work(harness) {
  return [
    ['session.started', { conversation_id: 'c1', harness, model: harness === 'codex' ? 'gpt-6.2-astra' : 'claude-opus-5-6',
      permission_mode: 'default', cwd: '/work/acme-api', capabilities: CAPABILITIES[harness] }],
    item('u1', { kind: 'user_message', text: 'Make the API client back off between retries.', delivery: 'start' }),
    ['turn.started', { turn_id: TURN, status: 'running', user_item_id: 'item:demo:u1' }],
    reply('a1', 'The client retries at a fixed delay. I’ll change it to back off.'),
    edit(harness, 'e1', 'src/client.ts'),
    reply('a2', 'Now the tests.'),
    command(harness, 'c1', 'npm test -- client'),
    reply('a3', 'They pass. The other two callers need the same change.'),
    edit(harness, 'e2', 'src/billing.ts'),
    edit(harness, 'e3', 'src/search.ts'),
    command(harness, 'c2', 'npm test'),
    reply('a4', 'All three callers back off now, and every test passes.'),
  ];
}

const QUESTIONS = [
  { id: 'q1', header: 'Limit', question: 'How many times should it retry?', multi_select: false,
    options: [{ label: 'Three times', description: 'What it does today.' }, { label: 'Five times' }] },
  { id: 'q2', header: 'Jitter', question: 'Add random jitter to the delay?', multi_select: false,
    options: [{ label: 'Yes' }, { label: 'No' }] },
];
function question(harness, questions) {
  return ['request.opened', { request_id: 'request:demo:q', turn_id: TURN, kind: 'user_input', status: 'pending',
    response_capability: { type: 'live', supports_feedback: false }, created_at: AT,
    tool_name: harness === 'codex' ? 'request_user_input' : 'AskUserQuestion', questions }];
}
function approval(harness) {
  return [item('p1', { kind: 'tool_call', status: 'waiting', completed_at: undefined,
    tool_name: harness === 'codex' ? 'shell' : 'Bash', tool_kind: 'command', input: { command: 'git push origin HEAD' } }),
  ['request.opened', { request_id: 'request:demo:p', item_id: 'item:demo:p1', turn_id: TURN, kind: 'command', status: 'pending',
    response_capability: { type: 'live', supports_feedback: harness !== 'codex' }, created_at: AT,
    tool_name: harness === 'codex' ? 'shell' : 'Bash', command: 'git push origin HEAD',
    offered_decisions: ['accept', 'decline', 'cancel'] }]];
}

// Opens the invented session in a fresh page.
async function openSession(chrome, size, harness, extra = []) {
  const page = await chrome.open(size);
  const pending = extra.find(([type]) => type === 'request.opened');
  const row = {
    id: SESSION, name: 'api-retry-backoff', status: 'active', kind: 'work', agent_runtime: 'sdk',
    agent_kind: harness === 'codex' ? 'codex' : 'claude-code', agent_display_name: harness === 'codex' ? 'Codex' : 'Claude Code',
    repo: 'acme-api', branch: 'feature/retry-backoff', worktree_path: '/work/acme-api',
    activity: pending ? 'waiting' : 'working', agent_state: pending ? 'waiting_permission' : 'working', working_since: AT,
    pending_request: pending ? { id: pending[1].request_id, kind: pending[1].kind, tool_name: pending[1].tool_name } : null,
    agent_runner: { context: { used_tokens: 84000, window_tokens: 200000 } },
    links: [{ id: 'l1', label: 'PR #12', url: 'https://github.com/acme/api/pull/12', type: 'pr' }],
  };
  await page.run((session, events) => {
    Object.assign(window.__server, {
      'list-sessions': { sessions: [session] },
      'list-sessions-live': { sessions: { [session.id]: { can_dispatch: true,
        pr: { has_pr: true, is_open: true, checks: 'failing', review: 'reviewRequired', merge: 'mergeable', failed_checks: ['unit'] } } } },
      'agent-events-subscribe': { mode: 'replay', events, high_water: events.length },
      'list-terminals': { terminals: [] },
      'get-config': { config: '{}' },
    });
  }, row, numbered(work(harness).concat(extra)));
  await page.run(async (id) => { await refreshSessions(); await refreshLive(); await selectSession(id); }, SESSION);
  await page.until('the log', () => document.querySelectorAll('#agent-log .agent-assistant').length === 4);
  await page.frames();
  return page;
}

async function shot(page, name) {
  if (!SHOTS) return;
  await new Promise((r) => setTimeout(r, 400)); // a dialog fades in
  await page.screenshot(path.join(SHOTS, name + '.png'));
}

// ---------------------------------------------------------------------------
// In-page measurements
// ---------------------------------------------------------------------------

// Every place in the log where something is drawn over what follows it.
function overlaps() {
  const out = [];
  const name = (n) => (n.dataset.itemId || n.className) + '';
  const lists = [document.getElementById('agent-log'), ...document.querySelectorAll('#agent-log .agent-group-body')];
  for (const list of lists) {
    const rows = [...list.children].filter((n) => n.getClientRects().length);
    rows.forEach((row, i) => {
      // The lowest thing the row draws, wherever its own box ends.
      // A closed row's body still has a box in Chrome, but isn't drawn.
      const inner = [row, ...(row.open ? row.querySelectorAll(':scope > .agent-row-body, :scope > .agent-row-body > *') : [])];
      const bottom = Math.max(...inner.map((n) => n.getBoundingClientRect().bottom));
      const next = rows[i + 1];
      if (next && bottom > next.getBoundingClientRect().top + 0.5) {
        out.push(name(row) + ' ends at ' + Math.round(bottom) + ', ' + name(next) + ' starts at '
          + Math.round(next.getBoundingClientRect().top));
      }
    });
  }
  return out;
}

// The composer's box and the controls beside it.
function composer() {
  const rect = (n) => { const r = n.getBoundingClientRect(); return { left: r.left, right: r.right, top: r.top, bottom: r.bottom, width: r.width }; };
  const form = document.getElementById('agent-composer');
  const controls = [...form.querySelectorAll('.compose-bar button')].filter((n) => n.getClientRects().length);
  const boxes = controls.concat(document.getElementById('agent-input')).map((n) => ({ id: n.id, r: rect(n) }));
  const bad = [];
  for (const { id, r } of boxes) {
    if (r.left < 0 || r.right > innerWidth + 0.5 || r.bottom > innerHeight + 0.5) bad.push(id + ' is off the screen');
  }
  boxes.forEach((a, i) => boxes.slice(i + 1).forEach((b) => {
    if (a.r.left < b.r.right - 0.5 && b.r.left < a.r.right - 0.5 && a.r.top < b.r.bottom - 0.5 && b.r.top < a.r.bottom - 0.5) {
      bad.push(a.id + ' covers ' + b.id);
    }
  }));
  return { width: Math.round(rect(document.getElementById('agent-input')).width), height: Math.round(form.getBoundingClientRect().height),
    controls: controls.map((n) => n.id), bad };
}

// The message an operator can see: the topmost thing at its own center.
function visibleMessage() {
  for (const node of document.querySelectorAll('.notice-toast, .modal-dialog-backdrop .text-prompt-card')) {
    const r = node.getBoundingClientRect();
    const top = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
    if (r.left >= 0 && r.right <= innerWidth && r.top >= 0 && r.bottom <= innerHeight && top && node.contains(top)) return node.textContent;
  }
  return null;
}

// ---------------------------------------------------------------------------
async function rows(chrome, where, size, harness) {
  const page = await openSession(chrome, size, harness);
  const tag = where + '-' + harness;
  const open = (id) => page.run((itemId) => {
    const row = document.querySelector('#agent-log details[data-item-id="' + itemId + '"]');
    row.querySelector(':scope > summary').click();
    return row.open;
  }, 'item:demo:' + id);
  const clean = async (name) => {
    await page.frames();
    const found = await page.run(overlaps);
    check(tag + ': ' + name, !found.length, found.join('; '));
  };
  await clean('closed rows don’t overlap');
  check(tag + ': the diff opens', await open('e1'));
  await clean('an opened diff pushes the rows after it down');
  await page.run(() => { document.getElementById('agent-log').scrollTop = 0; });
  await page.frames();
  await shot(page, tag + '-diff');
  check(tag + ': the command opens', await open('c1'));
  await clean('so does an opened command');
  check(tag + ': the group opens', await page.run(() => {
    const group = document.querySelector('#agent-log details.agent-group');
    group.querySelector(':scope > summary').click();
    return group.open;
  }));
  await page.until('the group’s calls', () => document.querySelectorAll('#agent-log .agent-group-body > *').length === 3);
  await open('e2');
  await open('c2');
  await clean('a diff and a command opened inside a group do too');
  await page.run(() => document.querySelector('#agent-log details.agent-group').scrollIntoView());
  await page.frames();
  await shot(page, tag + '-group');
  await page.close();
}

async function composers(chrome, harness) {
  const states = [
    ['question', [question(harness, QUESTIONS.slice(0, 1))]],
    ['first-of-two', [question(harness, QUESTIONS)]],
    ['last-of-two', [question(harness, QUESTIONS)], () => document.querySelector('.agent-question-option').click()],
    ['approval', approval(harness)],
    // Codex takes no feedback with a decline, so what is typed queues.
    ['approval-typed', approval(harness), () => {
      const input = document.getElementById('agent-input');
      input.value = 'Push to a branch instead';
      input.dispatchEvent(new Event('input', { bubbles: true }));
    }],
  ];
  for (const [name, extra, then] of states) {
    for (const size of [PHONE, { width: 320, height: 640, touch: true }, { width: 820, height: 1180, touch: true }]) {
      const page = await openSession(chrome, size, harness, extra);
      await page.until('the request', () => agentView.requests.size === 1 && !!document.querySelector(
        '#agent-question:not([hidden]), #agent-request-bar:not([hidden])'));
      if (then) {
        await page.run(then);
        if (name === 'last-of-two') await page.until('the last question', () => !document.getElementById('agent-prev').hidden);
      }
      await page.frames();
      const c = await page.run(composer);
      const tag = harness + ' ' + name + ' at ' + size.width + ' px';
      check(tag + ': the message box is at least 200 px wide', c.width >= 200, 'it is ' + c.width + ' px');
      check(tag + ': every control is on screen and clear of the others', !c.bad.length, c.bad.join('; '));
      const sends = harness === 'claude' || name !== 'approval';
      check(tag + ': Stop is there' + (sends ? ', and Send' : ''), c.controls.includes('agent-stop')
        && c.controls.includes('agent-send') === sends, c.controls.join(' '));
      if (process.env.CROW_WEB_TEST_VERBOSE) console.log('       ' + JSON.stringify(c));
      if (size === PHONE) await shot(page, 'phone-' + harness + '-' + name);
      await page.close();
    }
  }
}

// Every control of a model menu that isn't on screen and on top. Its list
// scrolls, so not what is in that.
const hiddenInMenu = (id) => [...document.querySelectorAll('#' + id + ' :is(button, select, input)')]
  .filter((n) => !n.closest('.agent-model-list') && n.getClientRects().length).filter((n) => {
    const r = n.getBoundingClientRect();
    const top = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
    return r.left < 0 || r.right > innerWidth || r.top < 0 || r.bottom > innerHeight || !top || !(n.contains(top) || top.contains(n));
  }).map((n) => n.dataset.fk || n.id);

// The model switcher's menu, on its models and on another agent's tab.
async function modelMenu(chrome, where, size) {
  const page = await openSession(chrome, size, 'claude');
  await page.run(async (id) => {
    const levels = ['low', 'medium', 'high', 'xhigh', 'max'];
    const models = Array.from({ length: 14 }, (_, i) => ({ value: 'm' + i, display_name: 'A model with a rather long name ' + i, supported_effort_levels: levels }));
    __server['get-agent-options'] = { model: 'm1', effort: 'xhigh', effort_levels: levels, ultracode: false, permission_mode: 'acceptEdits',
      permission_modes: [{ value: 'acceptEdits', label: 'Auto-accept edits', description: 'Auto-approve edits, ask before other actions.' }], models };
    __server['list-agents'] = { agents: ['claude-code', 'codex', 'opencode', 'grok', 'antigravity'].map((kind) => ({ kind, name: kind, available: true })) };
    await agentComposerLoadOptions(id, true);
    document.getElementById('agent-options').click();
  }, SESSION);
  await page.until('the rail', () => document.querySelectorAll('.agent-model-tab').length === 7);
  await page.frames();
  const lost = await page.run(hiddenInMenu, 'agent-pickers');
  check(where + ': every control of the model menu is on screen', !lost.length, lost.join(', '));
  const list = await page.run(() => { const l = document.querySelector('.agent-model-list'); return [l.clientHeight, l.scrollWidth - l.clientWidth]; });
  check(where + ': its list shows three models or more, none wider than it', list[0] >= 3 * 34 && list[1] <= 0, list.join(' '));
  await shot(page, 'model-menu-' + where);
  await page.run(() => document.querySelector('[data-fk="tab:codex"]').click());
  const lostToo = await page.run(hiddenInMenu, 'agent-pickers');
  check(where + ': and so is every control of the handoff', !lostToo.length, lostToo.join(', '));
  await page.close();
}

async function quickActions(chrome, where, size) {
  const page = await openSession(chrome, size, 'claude');
  const press = async (answer) => {
    await page.run((a) => {
      document.querySelectorAll('.notice-toast').forEach((n) => n.click());
      const ok = document.querySelector('.modal-dialog-backdrop .text-prompt-btn');
      if (ok) ok.click();
      window.__server['quick-action'] = a.error ? () => { throw new Error(a.error); } : a;
      const button = [...document.querySelectorAll('#detail-header .action-btn')].find((b) => b.textContent === 'Fix Checks');
      button.click();
    }, answer);
    return page.until('a message', visibleMessage).catch(() => null);
  };
  const held = 'the agent is waiting on an approval or question; Crow will send this once it is answered';
  const cases = [
    ['sent', { dispatched: true }, 'Fix Checks sent'],
    ['held', { dispatched: false, held: true, reason: held }, held],
    ['refused', { dispatched: false, reason: 'this session has no linked PR' }, 'this session has no linked PR'],
    ['failed', { error: 'Quick actions require tmux on the daemon host' }, 'Quick actions require tmux on the daemon host'],
  ];
  for (const [name, answer, want] of cases) {
    const said = await press(answer);
    check(where + ': Fix Checks ' + name + ' says so on screen', !!said && said.includes('Fix Checks') && said.includes(want),
      'it said ' + JSON.stringify(said));
    await shot(page, where + '-fix-checks-' + name);
  }
  await page.close();
}

// ---------------------------------------------------------------------------
// The Scorecard's Pipeline and Evals cards, with the widest invented numbers.
// ---------------------------------------------------------------------------
async function scorecard(chrome, where, size) {
  const page = await chrome.open(size);
  const big = { suites_per_merged_pr: 128.4, unasked_suites: 12, branch_updates_per_merge: 104.2, ship_to_merge_minutes: 1091.3, person_wait_minutes: 1439.6, needed_person: 128 };
  const days = Array.from({ length: 30 }, (_, i) => Object.assign({ day: new Date(Date.UTC(2026, 11, 28 - i)).toISOString().slice(0, 10),
    merged: 136, suites: 900, branch_updates: 700, unmatched_runs: i === 3 ? 2 : 0, complete: i > 0 },
  i % 7 === 4 ? { merged: 0, suites_per_merged_pr: null, unasked_suites: null, branch_updates_per_merge: null, ship_to_merge_minutes: null, person_wait_minutes: null, needed_person: 0 } : big));
  const repo = (name, gated) => ({ repo: name, read_at: AT, error: null, label_gated: gated, suite_workflows: ['.github/workflows/test.yml'],
    recent: Object.assign({ from: '2026-12-27', to: '2026-12-28', merged: 272 }, big),
    normal: Object.assign({}, big, { unasked_suites: null }),
    alerts: [{ metric: 'suites_per_merged_pr', text: '128.4 full suites per merged PR. Normal here is 3.2.' }], days });
  const cases = ['empty-pr-body', 'rebase-only-conflict-reviewed', 'reviewer-approves-while-held-and-the-label-comes-back']
    .map((name) => ({ name, passed: 2, total: 3, errors: 1, expected_failure: false, delta: 0.67, change: 'worse', before: { passed: 3, total: 3, at: AT } }));
  await page.run((numbers) => {
    window.__server['get-merge-numbers'] = numbers;
    window.__server['get-scorecard'] = { telemetryEnabled: false, telemetryCapturing: false, snapshotCount: 0,
      currentWeek: { weekStartMillis: 1766966400000 }, priorWeeks: [], sessions: [] };
  }, {
    pipeline: { targets: { suites_per_merged_pr: 1.5, unasked_suites: 0, branch_updates_per_merge: 1, ship_to_merge_minutes: 30, person_wait_minutes: null },
      repos: [repo('acme-industries/warehouse-inventory-api', true), repo('acme/site', false)], not_read: [] },
    evals: [
      { suite: 'field', title: 'Field evals', command: 'x', folder: '/x', unreadable_runs: 0, last: { at: AT, model: 'claude-haiku-4-5-20251001',
        commit: '0123456789abcdef', uncommitted: true, partial: true, unreadable: 1, passed: 6, total: 9, cases } },
      { suite: 'skills', title: 'Skill evals', command: 'bash evals/run-skills.sh', folder: '/x', unreadable_runs: 0, last: null },
    ],
  });
  await page.run(() => { selectBoard('scorecard'); });
  await page.until('the cards', () => document.querySelectorAll('.score-pipeline, .score-evals').length === 2);
  await shot(page, where + '-scorecard');
  await page.run(() => { document.querySelectorAll('.merge-details').forEach((d) => { d.open = true; }); });
  await page.frames();
  const wide = await page.run(() => {
    const board = document.getElementById('board');
    const right = Math.min(innerWidth, board.getBoundingClientRect().right);
    const out = [...board.querySelectorAll('.score-pipeline *, .score-evals *')]
      .filter((n) => n.getClientRects().length && (n.getBoundingClientRect().right > right + 0.5 || n.scrollWidth > n.clientWidth + 1 && n.clientWidth > 0))
      .map((n) => n.tagName + '.' + n.className + ' ' + n.textContent.slice(0, 40));
    if (board.scrollWidth > board.clientWidth) out.push('#board scrolls sideways');
    if (document.documentElement.scrollWidth > innerWidth) out.push('the page scrolls sideways');
    return out;
  });
  check(where + ': the Scorecard’s Pipeline and Evals cards fit', wide.length === 0, wide.slice(0, 6).join('\n       '));
  await shot(page, where + '-scorecard-open');
  await page.close();
}

// ---------------------------------------------------------------------------
// New: one box that starts anything (crow#1988).
// ---------------------------------------------------------------------------
async function newBox(chrome, where, size) {
  const page = await chrome.open(size);
  const modes = [['plan', 'Plan'], ['default', 'Manual'], ['acceptEdits', 'Accept edits'], ['auto', 'Auto']]
    .map(([value, label]) => ({ value, label, description: 'Claude edits files and runs commands on its own, and asks before the risky ones.' }));
  const agent = (kind, name, models) => ({ kind, name, available: true, work_runtime: 'sdk', manager_runtime: 'sdk',
    review_runtime: 'sdk', sdk_problem: null, effort_levels: ['low', 'medium', 'high'], permission_modes: modes,
    models: models.map((m) => ({ value: m, display_name: m, supported_effort_levels: ['low', 'medium', 'high'], supports_auto_mode: true })) });
  await page.run((agents) => {
    localStorage.removeItem('crow.newBox.options');
    window.__server['workspace-list'] = { workspaces: [{ id: 'w1', name: 'Acme Industries' }] };
    window.__server['defaults-get'] = { defaults: { manager_workspace: 'Acme Industries' } };
    window.__server['workspace-repos'] = { path: '/work', repos: [{ name: 'warehouse-inventory-api' }, { name: 'site' }] };
    window.__server['start-options'] = { agents, defaults: { work: { agent: 'claude-code', permission_mode: 'plan' },
      manager: { agent: 'claude-code', permission_mode: 'auto' }, review: { agent: 'claude-code', permission_mode: 'auto' } } };
    window.__server['start-preview'] = (p) => ({ url: p.url, kind: /pull/.test(p.url) ? 'pull_request' : 'issue',
      repo: 'acme-industries/warehouse-inventory-api', number: 1042, author: 'octocat', state: 'open', mine: true, self_review: true,
      title: 'Counts go negative when two pickers scan the same shelf at once', workspace: 'Acme Industries', clones_repo: true,
      session: null, problem: null });
    window.__server['work-on-issue'] = { route: 'start-work', status: 'error', step: 'create_worktree',
      message: 'fatal: a branch named feature/warehouse-inventory-api-1042-counts-go-negative already exists',
      fallback_manager: { id: 'm1', name: 'setup warehouse-inventory-api-1042' } };
    document.querySelector('.nav-plus').click();
  }, [agent('claude-code', 'Claude Code', ['opus', 'sonnet']), agent('codex', 'Codex', ['gpt-5.5-codex']),
    agent('opencode', 'OpenCode', []), agent('grok', 'Grok Build', []), agent('antigravity', 'Antigravity', [])]);
  await page.until('the box', () => quickSpawnDraft.options && quickSpawnDraft.options.agents.length === 5
    && document.querySelectorAll('.qs-repo option').length >= 3);
  // The phone's sidebar slides away over the box.
  await new Promise((resolve) => setTimeout(resolve, 400));
  const problems = () => page.run(() => {
    const out = [];
    const board = document.getElementById('board');
    if (document.documentElement.scrollWidth > innerWidth || board.scrollWidth > board.clientWidth) out.push('it scrolls sideways');
    const card = document.querySelector('.quick-spawn');
    const all = [...card.querySelectorAll('textarea, select, button, summary, a, .nb-plan, .qs-note, .qs-error, .nb-mic-note')]
      .filter((n) => n.getClientRects().length && n.checkVisibility({ contentVisibilityAuto: true }));
    for (const n of all) {
      n.scrollIntoView({ block: 'nearest' });
      const r = n.getBoundingClientRect();
      const name = n.className || n.tagName;
      if (r.left < 0 || r.right > innerWidth || r.top < -1 || r.bottom > innerHeight + 1) out.push(name + ' is off the screen: ' + [r.left, r.top, r.right, r.bottom].map(Math.round));
      const top = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
      if (!top || !(n.contains(top) || top.contains(n) && top.closest('.quick-spawn'))) out.push(name + ' is covered');
      for (const m of all) {
        if (m === n || n.contains(m) || m.contains(n)) continue;
        const b = m.getBoundingClientRect();
        if (r.left < b.right - 1 && b.left < r.right - 1 && r.top < b.bottom - 1 && b.top < r.bottom - 1) out.push(name + ' covers ' + (m.className || m.tagName));
      }
    }
    board.scrollTop = 0;
    return out;
  });
  const type = (text) => page.run((t) => {
    const box = document.querySelector('.qs-prompt');
    box.value = t;
    box.dispatchEvent(new Event('input', { bubbles: true }));
  }, text);
  const pick = (sel, value) => page.run((s, v) => {
    const n = document.querySelector(s);
    n.value = v;
    n.dispatchEvent(new Event('change', { bubbles: true }));
  }, sel, value);
  const URL_OF = 'https://github.com/acme-industries/warehouse-inventory-api/';
  const states = [
    ['empty', () => pick('.qs-repo', 'site'), 'Say what you want done'],
    // The microphone (crow#2068): this server has no crowd to offer it.
    ['dictating', () => page.run(() => {
      dictationOffer = { available: true, needs_download: false };
      quickSpawnDraft.dictation = { state: 'listening', started: Date.now() - 83000,
        heard: 'The header overlaps the sidebar on my phone when I open the ticket board. '.repeat(6) };
      quickSpawnRerender();
    }), 'Listening'],
    ['dictation-failed', () => page.run(() => {
      quickSpawnDraft.dictation = { state: 'failed', blob: new Blob(['x']),
        message: 'What you said wasn’t written down: the speech model couldn’t be downloaded: The Internet connection appears to be offline.' };
      quickSpawnRerender();
    }), 'Say what you want done'],
    ['dictation-off', () => page.run(() => { quickSpawnDraft.dictation = null; quickSpawnRerender(); }), 'Say what you want done'],
    ['request', async () => { await pick('.qs-repo', 'warehouse-inventory-api'); await type('Stop the counts going negative.'); },
      'Starts a Claude session in warehouse-inventory-api'],
    ['options', async () => {
      const press = (fk) => page.run((k) => document.querySelector('#nb-agent-pickers [data-fk="' + k + '"]').click(), fk);
      await page.run(() => document.getElementById('nb-agent-options').click());
      for (const fk of ['tab:codex', 'model:gpt-5.5-codex', 'effort:high']) await press(fk);
      await pick('#nb-agent-mode', 'auto');
      await page.frames();
      const lost = await page.run(hiddenInMenu, 'nb-agent-pickers');
      check(where + ': every control of New\'s model menu is on screen', !lost.length, lost.join(', '));
      const spill = await page.run(() => document.querySelector('#nb-agent-pickers .agent-model-add').getBoundingClientRect().bottom
        - document.querySelector('#nb-agent-pickers .agent-model-rail').getBoundingClientRect().bottom);
      check(where + ': and its rail holds every agent', spill <= 0, String(spill));
      const list = await page.run(() => document.querySelector('#nb-agent-pickers .agent-model-list').clientHeight);
      check(where + ': and its list shows three models or more', list >= 3 * 34, String(list));
      await shot(page, where + '-new-model-menu');
      await press('done');
    }, 'Starts a Codex session'],
    ['manager', () => pick('.qs-repo', '/manager'), 'Starts a Codex Manager'],
    ['pull-request', () => type(URL_OF + 'pull/1042'), 'on its branch'],
    ['issue', () => type(URL_OF + 'issues/1042'), 'It clones'],
    ['failed', () => page.run(() => { document.querySelector('.qs-send').click(); }), null],
  ];
  for (const [name, act, want] of states) {
    await act();
    await page.until(name, (w) => (w ? document.querySelector('.nb-plan').textContent.includes(w)
      : !document.querySelector('.qs-error').hidden), want);
    await page.frames();
    const wrong = await problems();
    check(where + ': New, ' + name, wrong.length === 0, wrong.slice(0, 6).join('\n       '));
    await shot(page, where + '-new-' + name);
  }
  await page.close();
}

// Headless Chrome has no on-screen keyboard, so a fake visualViewport shrinks
// as iOS's does, leaving the layout alone.
const fakeKeyboard = (page) => page.run(() => {
  const vv = new EventTarget();
  Object.assign(vv, { height: innerHeight, width: innerWidth, offsetTop: 0, offsetLeft: 0, scale: 1 });
  Object.defineProperty(window, 'visualViewport', { configurable: true, value: vv });
  composerViewport.vv = null;
  composerViewportInit();
});
async function keyboardUp(page, px) {
  await page.run((h) => { visualViewport.height = innerHeight - h; visualViewport.dispatchEvent(new Event('resize')); }, px);
  await page.frames();
}
// Safari's own bars take some of an iPhone's screen, and its keyboard has one.
const SAFARI = { width: 390, height: 664, touch: true };
const LANDSCAPE = { width: PHONE.height, height: PHONE.width, touch: true };

// A session with its header and an Artifacts strip, being typed in.
async function sessionKeyboard(chrome, where, size, keyboard, extra) {
  const page = await openSession(chrome, size, 'claude', extra);
  await fakeKeyboard(page);
  await page.run(() => {
    const strip = document.getElementById('detail-artifacts');
    strip.className = 'has-artifacts';
    strip.innerHTML = '<div class="artifacts-header">Artifacts</div><div class="artifacts-strip"><div style="height:56px">x</div></div>';
    document.getElementById('agent-input').focus();
  });
  await keyboardUp(page, keyboard);
  const at = () => page.run(() => {
    const r = document.getElementById('agent-input').getBoundingClientRect();
    return { top: r.top, bottom: r.bottom, box: document.querySelector('#agent-view .compose-box').getBoundingClientRect().bottom,
      end: visualViewport.height, header: document.getElementById('detail-header').offsetHeight };
  });
  let s = await at();
  check(where + ': the message box is above the keyboard', s.bottom > s.top && s.top >= 0 && s.bottom <= s.end, JSON.stringify(s));
  check(where + ': …and so are its buttons', s.box <= s.end, JSON.stringify(s));
  await shot(page, where.replace(/\W+/g, '-') + '-session-keyboard');
  await keyboardUp(page, 0);
  s = await at();
  check(where + ': …and the header is back once the keyboard goes', s.header > 0, JSON.stringify(s));
  await page.close();
}

// Chrome on Android shrinks the page itself for its keyboard, so here the page
// is resized, also turned while the keyboard is up.
async function sessionAndroid(chrome) {
  const page = await openSession(chrome, SAFARI, 'claude');
  await page.run(() => {
    const strip = document.getElementById('detail-artifacts');
    strip.className = 'has-artifacts';
    strip.innerHTML = '<div style="height:81px">x</div>';
    document.getElementById('agent-input').focus();
  });
  const at = async (width, height) => {
    await page.resize(width, height);
    await page.until('the new size', (w, h) => innerWidth === w && innerHeight === h, width, height);
    await page.frames();
    return page.run(() => {
      const r = document.getElementById('agent-input').getBoundingClientRect();
      return { top: r.top, bottom: r.bottom, end: innerHeight, header: document.getElementById('detail-header').offsetHeight };
    });
  };
  const typing = async (what, width, height) => {
    const s = await at(width, height);
    check('phone, Android: the message box is above the keyboard' + what, s.header === 0 && s.top >= 0 && s.bottom <= s.end, JSON.stringify(s));
  };
  const whole = async (what, width, height) => {
    const s = await at(width, height);
    check('phone, Android: the header is back once the keyboard goes' + what, s.header > 0, JSON.stringify(s));
  };
  await typing('', 390, 284);
  await typing(', turned on its side', 844, 150);
  await typing(', as a bar above it goes', 844, 190);
  await typing(', turned back', 390, 284);
  await whole('', 390, 664);
  await typing(', up again', 390, 284);
  await typing(', turned again', 844, 150);
  await whole(', on its side', 844, 340);
  await page.close();
}

// The terminal's prompt is its last row, so all of its host has to show.
async function terminalKeyboard(chrome, where, size, keyboard) {
  const page = await openSession(chrome, size, 'claude');
  await fakeKeyboard(page);
  await page.run(() => {
    document.getElementById('app').classList.remove('agent-active');
    const strip = document.getElementById('detail-artifacts');
    strip.className = 'has-artifacts';
    strip.innerHTML = '<div style="height:81px">x</div>';
    ensureTerminal();
    // Its own addon listens to the real visualViewport, from before the fake.
    term.loadAddon(new CrowViewportAddon.CrowViewportAddon({ onResize: fitTerminal }));
    term.focus();
  });
  await page.frames();
  await keyboardUp(page, keyboard);
  await page.frames();
  const s = await page.run(() => {
    const r = document.getElementById('terminal').getBoundingClientRect();
    return { top: r.top, bottom: r.bottom, end: visualViewport.height, focus: document.activeElement.className };
  });
  check(where + ': the terminal ends at the keyboard, with room to read', s.bottom <= s.end + 1 && s.bottom - s.top > 100, JSON.stringify(s));
  await shot(page, where + '-terminal-keyboard');
  await page.close();
}

// New with a phone's keyboard up.
async function newBoxKeyboard(chrome, where, size, keyboard) {
  const page = await chrome.open(size);
  await fakeKeyboard(page);
  await page.run(() => {
    window.__server['workspace-list'] = { workspaces: [{ id: 'w1', name: 'Acme Industries' }] };
    window.__server['defaults-get'] = { defaults: { manager_workspace: 'Acme Industries' } };
    window.__server['workspace-repos'] = { path: '/work', repos: [{ name: 'site' }] };
    document.querySelector('.nav-plus').click();
  });
  await page.until('the box', () => document.querySelectorAll('.qs-repo option').length >= 2);
  await new Promise((resolve) => setTimeout(resolve, 400));
  const seen = () => page.run(() => {
    const at = (s) => { const r = document.querySelector(s).getBoundingClientRect(); return [Math.round(r.top), Math.round(r.bottom)]; };
    const board = document.getElementById('board');
    return { text: at('.qs-prompt'), box: at('.qs-box'), end: visualViewport.height, scroll: board.scrollTop, max: board.style.maxHeight };
  });
  await page.run(() => document.querySelector('.qs-prompt').focus());
  await keyboardUp(page, keyboard);
  let s = await seen();
  check(where + ': New, the text box is above the keyboard', s.text[0] >= 0 && s.text[1] <= s.end, JSON.stringify(s));
  if (s.box[1] - s.box[0] < s.end - 16) check(where + ': …and so is the rest of its box', s.box[0] >= 0 && s.box[1] <= s.end, JSON.stringify(s));
  await shot(page, where + '-new-keyboard');
  await page.run(() => { document.getElementById('board').scrollTop = 0; visualViewport.dispatchEvent(new Event('scroll')); });
  await page.frames();
  s = await seen();
  check(where + ': …and scrolling away from it isn\'t undone', s.scroll === 0, JSON.stringify(s));
  await keyboardUp(page, 0);
  s = await seen();
  check(where + ': …and the page is whole again once the keyboard goes', s.max === '', JSON.stringify(s));
  await page.close();
}

// The CI chip (crow#2007) in the header and on the sidebar row: every state on
// screen and clear of its neighbours, in the light and dark skins.
const CI_CHIPS = [
  ['waiting', 'Waiting for ci:full', { label: false, awaits_label: true, queue: { phase: 'waiting', reasons: ['not approved yet'] } }, 'unknown'],
  ['next', 'CI queue: next', { label: false, awaits_label: true, queue: { phase: 'next', reasons: [] } }, 'unknown'],
  ['updating', 'CI queue: updating', { label: false, awaits_label: true, queue: { phase: 'updating', reasons: [] } }, 'unknown'],
  ['running', 'ci:full · running', { label: true, suite: 'running' }, 'pending'],
  ['passed', 'ci:full · passed', { label: true, suite: 'passed' }, 'passing'],
  ['failed', 'ci:full · failed', { label: true, suite: 'failed' }, 'failing'],
  // The longest words the merge train gives it (crow#1978).
  ['train', 'Train 12 of 15 · needs you: stale approval', { label: false, awaits_label: true, queue: { phase: 'waiting',
    reasons: [], train: { place: 12, of: 15, state: 'needs_you', stop: 'stale_approval', shadow: true } } }, 'unknown'],
  ['train-labeled', 'ci:full · running · train 12 of 15', { label: true, suite: 'running', queue: { phase: 'updating',
    reasons: [], train: { place: 12, of: 15, state: 'testing', stop: null, shadow: true } } }, 'pending'],
];

// The Merge train page (crow#1978) with long titles, in the light and dark
// skins, with the CI queue on it too.
async function mergeTrain(chrome, where, size) {
  const page = await chrome.open(size);
  const car = (place, number, title, state, over) => Object.assign({ place, number, title,
    url: 'https://github.com/acme-industries/warehouse-inventory-api/pull/' + number, state, stop: null, has_turn: place === 1,
    next_step: null, reasons: [], session: { id: 'S' + number, name: 'warehouse-' + number } }, over);
  await page.run((train, compared, queue) => {
    Object.assign(window.__server, { 'get-merge-train': train, 'get-merge-train-comparison': compared, 'get-ci-queue': queue });
  }, { enabled: true, shadow: true, repos: [{ repo: 'acme-industries/warehouse-inventory-api', cars: [
    car(1, 4821, 'Count reserved stock once per order line, not once per warehouse', 'testing',
      { next_step: 'add_ci_full', reasons: ['it needs its full suite'] }),
    car(2, 4822, 'Paginate', 'ready', { reasons: ['1 PR ahead of it'] }),
    car(3, 4823, 'RetryTheNightlySupplierImportWhenTheConnectionDropsHalfwayThroughAPage', 'needs_you',
      { stop: 'red_checks', reasons: ['its checks failed (Test (PostgreSQL), Lint, Quick checks)'] }),
    car(4, 4824, 'Add a dry run', 'queued', { reasons: ['not approved yet'] }),
  ], merged: [{ number: 4810, url: 'https://github.com/a/b/pull/4810' }], unreadable: [] }] },
  { repos: [{ repo: 'acme-industries/warehouse-inventory-api', target_suites_per_pr: 1.5,
    planned: { suites_per_pr: 1.12, merges: 14, merges_refused: 0 }, happened: { suites_per_pr: 4.5 },
    prs: [{ number: 4810, outcome: 'merged_before_the_plan', planned_suites: 1, suites: 5, merged_at: AT }] }] },
  { enabled: true, auto_merge_watcher_enabled: true, repos: [{ repo: 'acme-industries/warehouse-inventory-api', next: 4822,
    queue: [{ number: 4822, title: 'Paginate', url: 'https://github.com/a/b/pull/4822', ready: true, reasons: [] }],
    let_run: [], manual_merge: [], foreign_labeled: [], decisions: [], events: [] }] });
  await page.run(() => { selectBoard('merge-train'); });
  await page.until('the train', () => document.querySelectorAll('.train-car').length === 4);
  await page.run(() => { document.querySelectorAll('.merge-details').forEach((d) => { d.open = true; }); });
  for (const theme of ['dark', 'light']) {
    await page.run((t) => { document.documentElement.setAttribute('data-theme', t); }, theme);
    await page.frames();
    const wide = await page.run(() => {
      const board = document.getElementById('board');
      const right = Math.min(innerWidth, board.getBoundingClientRect().right);
      const out = [...board.querySelectorAll('*')].filter((n) => n.getClientRects().length && n.getBoundingClientRect().right > right + 0.5)
        .map((n) => n.tagName + '.' + n.className + ' ' + n.textContent.slice(0, 40));
      if (board.scrollWidth > board.clientWidth) out.push('#board scrolls sideways');
      return out;
    });
    check(where + ' ' + theme + ': the Merge train page fits', wide.length === 0, wide.slice(0, 6).join('\n       '));
    await shot(page, where + '-merge-train-' + theme);
  }
  await page.close();
}

// The Manager as a list of what is open (manager-list.js), with long names.
async function managerList(chrome, where, size) {
  const page = await chrome.open(size);
  const url = 'https://github.com/acme-industries/warehouse-inventory-api/issues/48';
  await page.run((sessions, entries) => {
    Object.assign(window.__server, {
      'list-sessions': { sessions, flags: { 'manager.openList': true } },
      'list-dispatch-log': { entries, capacity: 200 },
    });
  }, [
    { id: '00000000-0000-0000-0000-000000000000', name: 'Manager', kind: 'manager', status: 'active', is_primary_manager: true },
    { id: 'F1', name: 'setup warehouse-inventory-api-48', kind: 'manager', status: 'active' },
    { id: 'S1', name: 'warehouse-inventory-api-51-retry-the-nightly-supplier-import', kind: 'work', status: 'active',
      repo: 'acme-industries/warehouse-inventory-api', ticket_title: 'Retry the nightly supplier import when the connection drops',
      ticket_badge: '#51', ticket_url: url, links: [{ type: 'pr', label: 'PR #4821', url }],
      needs_you: [{ kind: 'merge_blocked', message: 'The merge is blocked: Test (PostgreSQL), Lint and Quick checks failed' }] },
    { id: 'S2', name: 'paginate', kind: 'work', status: 'active', repo: 'acme-industries/warehouse-inventory-api' },
  ], [{ id: 'e1', at: AT, url: url + '1', origin: 'crow:auto', explore: false, status: 'error', step: 'create_worktree',
    message: 'fatal: /Users/someone/Dev/Acme/warehouse-inventory-api-48-count-reserved-stock already exists',
    fallback_session_id: 'F1', fallback_session_name: 'setup warehouse-inventory-api-48', no_fallback_reason: null }]);
  await page.run(async () => { await refreshSessions(); selectBoard('manager'); });
  await page.until('the list', () => document.querySelectorAll('.manager-list-row').length === 3
    && document.querySelectorAll('#board .dispatch-entry').length === 1);
  const wide = await page.run(() => {
    const board = document.getElementById('board');
    const right = Math.min(innerWidth, board.getBoundingClientRect().right);
    return [...board.querySelectorAll('*')].filter((n) => n.getClientRects().length && n.getBoundingClientRect().right > right + 0.5)
      .map((n) => n.tagName + '.' + n.className + ' ' + n.textContent.slice(0, 40));
  });
  check(where + ': the Manager list fits', wide.length === 0, wide.slice(0, 6).join('\n       '));
  await shot(page, where + '-manager-list');
  await page.close();
}

// Every text under `selector` with a contrast under 4.5 against what is painted
// behind it, washes included, but for two badges every page shares. Runs in
// the page.
function faintText(selector) {
  const canvas = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
  const paint = (colors) => {
    canvas.clearRect(0, 0, 1, 1);
    for (const c of colors) { canvas.fillStyle = c; canvas.fillRect(0, 0, 1, 1); }
    return [...canvas.getImageData(0, 0, 1, 1).data].slice(0, 3);
  };
  const light = (rgb) => rgb.map((v) => v / 255).map((c) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4))
    .reduce((sum, c, i) => sum + c * [0.2126, 0.7152, 0.0722][i], 0);
  const bad = [];
  for (const node of document.querySelectorAll(selector + ' *')) {
    const own = [...node.childNodes].some((n) => n.nodeType === 3 && n.nodeValue.trim());
    if (!own || !node.getClientRects().length || node.matches('button:disabled, .group-count, .status-badge')) continue;
    const grounds = [];
    for (let n = node; n; n = n.parentElement) grounds.unshift(getComputedStyle(n).backgroundColor);
    const [a, b] = [light(paint(grounds.concat(getComputedStyle(node).color))), light(paint(grounds))];
    const ratio = (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
    if (ratio < 4.5) bad.push('"' + node.textContent.slice(0, 30) + '" has contrast ' + ratio.toFixed(1));
  }
  return bad;
}

// The Machines page (machines-map.js): the map and the list, with nothing turned
// on and with everything, in both themes.
async function machinesPage(chrome, where, size) {
  const scenes = require('./fixtures/machines');
  for (const [name, scene] of [['alone', scenes.ALONE], ['full', scenes.FULL]]) {
    const page = await chrome.open(size);
    await page.run((answers) => { Object.assign(window.__server, answers); }, scenes.answers(scene));
    await page.run(async () => { localStorage.removeItem('crow.machines.view'); uiConfig.isLocal = innerWidth > 720; await refreshSessions(); selectBoard('machines'); });
    await page.until('the page', (n) => document.querySelectorAll('#board .mmap-node').length === n, name === 'full' ? 6 : 2);
    const first = size.touch ? 'list' : 'map';
    check(where + ' ' + name + ': it opens as a ' + first, await page.run((v) => !!document.querySelector(v === 'map' ? '#board .mmap' : '#board .mmap-list'), first));
    for (const view of ['list', 'map']) {
      await page.run((v) => { document.querySelector('#board [data-view="' + v + '"]').click(); }, view);
      await page.frames();
      if (view === 'list') {
        await page.run(() => { document.querySelectorAll('#board .mmap-node.machine')[document.querySelectorAll('#board .mmap-node.machine').length > 1 ? 1 : 0].click(); });
        check(where + ' ' + name + ': a card in the list opens its details under it', await page.run(() => {
          const open = document.querySelector('#board [aria-expanded="true"]');
          return !!open && open.nextElementSibling.matches('.mmap-detail');
        }));
      }
      for (const theme of ['dark', 'light']) {
        await page.run((t) => { document.documentElement.setAttribute('data-theme', t); }, theme);
        await page.frames();
        const found = await page.run(() => {
          const board = document.getElementById('board');
          const box = (n) => n.getBoundingClientRect();
          const right = Math.min(innerWidth, box(board).right);
          const out = [...board.querySelectorAll('*')].filter((n) => !n.closest('.mmap') && n.getClientRects().length && box(n).right > right + 0.5)
            .map((n) => 'off the side: ' + n.className + ' ' + n.textContent.slice(0, 40));
          if (board.scrollWidth > board.clientWidth) out.push('#board scrolls sideways');
          // On the map nothing covers anything, and every card's text fits its height.
          const placed = [...board.querySelectorAll('.mmap [data-map]')];
          placed.forEach((a, i) => placed.slice(i + 1).forEach((b) => {
            const [p, q] = [box(a), box(b)];
            if (p.left < q.right && q.left < p.right && p.top < q.bottom && q.top < p.bottom) out.push(a.textContent + ' covers ' + b.textContent);
          }));
          const map = board.querySelector('.mmap');
          for (const n of placed) {
            if (n.matches('.mmap-node') ? n.scrollHeight > n.clientHeight + 1 : n.scrollWidth > n.clientWidth) out.push('cut off: ' + n.textContent);
            if (box(n).right > box(map).right || box(n).bottom > box(map).bottom) out.push('off the map: ' + n.textContent);
          }
          for (const c of board.querySelectorAll('.mmap .mmap-chip')) if (box(c).right > box(c.closest('.mmap-node')).right) out.push('chip cut off: ' + c.textContent);
          return out;
        });
        check([where, name, view, theme].join(' ') + ': it fits', found.length === 0, found.slice(0, 6).join('\n       '));
        const faint = await page.run(faintText, '#board .mmap-page');
        check([where, name, view, theme].join(' ') + ': every text can be read', faint.length === 0, faint.slice(0, 6).join('\n       '));
        await shot(page, [where, 'machines', name, view, theme].join('-'));
      }
    }
    if (name === 'full' && !size.touch) {
      const lit = await page.run(() => {
        const card = [...document.querySelectorAll('#board .mmap-node')].find((n) => n.textContent.startsWith('Mac mini'));
        card.dispatchEvent(new PointerEvent('pointerover', { bubbles: true, pointerType: 'mouse' }));
        return [...document.querySelectorAll('#board .mmap .hit')].map((n) => n.textContent || 'wire').length;
      });
      // The Mac mini, its two wires and their labels, this browser and Corveil.
      check(where + ': hover lights one hop', lit === 7, String(lit));
      await page.frames();
      await new Promise((r) => setTimeout(r, 250));
      await shot(page, where + '-machines-hover');
    }
    await page.close();
  }
}

async function ciChips(chrome, where, size) {
  const page = await openSession(chrome, size, 'claude');
  for (const [name, label, ci, checks] of CI_CHIPS) {
    await page.run(async (id, facts, state) => {
      const live = window.__server['list-sessions-live'].sessions[id];
      window.__server['list-sessions-live'] = { sessions: { [id]: Object.assign({}, live, { ci_full: facts,
        pr: Object.assign({}, live.pr, { checks: state, has_merge_label: true }) }) } };
      await refreshLive();
    }, SESSION, ci, checks);
    for (const theme of ['dark', 'light']) {
      await page.run((t) => { document.documentElement.setAttribute('data-theme', t); }, theme);
      await page.frames();
      const seen = await page.run((want) => {
        const parts = [...document.querySelectorAll('#detail-header .pr-stat')];
        const boxes = parts.map((n) => n.getBoundingClientRect());
        const at = parts.findIndex((n) => n.textContent === want);
        if (at < 0) return 'it is missing: ' + parts.map((n) => n.textContent).join(', ');
        const r = boxes[at];
        if (!r.width || r.left < 0 || r.right > innerWidth) return 'it is off the screen';
        if (r.height > 24) return 'it wraps: ' + r.height + ' px high';
        const hit = boxes.some((b, i) => i !== at && r.left < b.right && b.left < r.right && r.top < b.bottom && b.top < r.bottom);
        if (hit) return 'it covers another part';
        const top = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
        return parts[at].contains(top) ? '' : 'something covers it';
      }, label);
      check(where + ' ' + theme + ': ' + label, !seen, seen);
      await shot(page, where + '-ci-' + name + '-' + theme);
    }
  }
  await page.close();
}

// ---------------------------------------------------------------------------
// The release card, as crowd sends it in each state (release-card.test.js has
// the words).
// ---------------------------------------------------------------------------
const RELEASES = require('./fixtures/release-cards.json');

function releaseState(name) {
  const shift = Date.now() - 60000 - Date.parse(RELEASES[name].now);
  return JSON.parse(JSON.stringify(RELEASES[name]), (k, v) => (typeof v === 'string' && /^\d{4}-\d\d-\d\dT[\d:]+Z$/.test(v)
    ? new Date(Date.parse(v) + shift).toISOString() : v));
}

// The dialog that tags (crow#2018): on the screen, readable, open on Cancel.
function releaseDialogProblems() {
  const card = document.querySelector('.modal-dialog-backdrop .text-prompt-card');
  const box = card.getBoundingClientRect();
  const bad = [];
  if (box.left < 0 || box.right > innerWidth || box.top < 0 || box.bottom > innerHeight) bad.push('it leaves the screen');
  if (card.scrollWidth > card.clientWidth) bad.push('it scrolls sideways');
  const buttons = [...card.querySelectorAll('button')];
  if (document.activeElement !== buttons[0] || buttons[0].textContent !== 'Cancel') bad.push('it doesn’t open on Cancel');
  if (buttons.some((b) => b.getBoundingClientRect().bottom > box.bottom)) bad.push('a button is cut off');
  if (!card.textContent.includes('a'.repeat(40))) bad.push('the commit isn’t whole');
  return bad.join('; ');
}

// What is wrong with how the card is drawn: "" when nothing is.
function releaseCardProblems(terminal) {
  const card = document.getElementById('detail-release');
  const box = card.getBoundingClientRect();
  const under = document.getElementById(terminal ? 'terminal-wrap' : 'agent-log').getBoundingClientRect();
  const bad = [];
  if (box.left < 0 || box.right > innerWidth + 0.5) bad.push('it is wider than the screen');
  if (card.scrollWidth > card.clientWidth) bad.push('it scrolls sideways');
  if (box.top < document.getElementById('detail-header').getBoundingClientRect().bottom - 0.5) bad.push('it covers the header');
  if (box.bottom > under.top + 0.5) bad.push('it covers the session');
  if (under.height < 140) bad.push('the session is left ' + Math.round(under.height) + ' px');
  // Contrast of every text on it, against the card (its panels are close to it).
  const canvas = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
  const rgb = (color, over) => {
    canvas.clearRect(0, 0, 1, 1);
    for (const c of [over, color]) { if (c) { canvas.fillStyle = c; canvas.fillRect(0, 0, 1, 1); } }
    return [...canvas.getImageData(0, 0, 1, 1).data].slice(0, 3);
  };
  const light = (c) => {
    const [r, g, b] = c.map((v) => (v / 255 <= 0.04045 ? v / 255 / 12.92 : ((v / 255 + 0.055) / 1.055) ** 2.4));
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  for (const node of card.querySelectorAll('*')) {
    const own = [...node.childNodes].some((n) => n.nodeType === 3 && n.nodeValue.trim());
    if (!own || !node.getClientRects().length || node.matches('.release-sr, button:disabled')) continue;
    let ground = getComputedStyle(card).backgroundColor;
    for (let n = node; n !== card; n = n.parentElement) {
      const c = getComputedStyle(n).backgroundColor;
      if (c !== 'rgba(0, 0, 0, 0)') { ground = c; break; }
    }
    const [a, b] = [light(rgb(getComputedStyle(node).color, ground)), light(rgb(ground))];
    const ratio = (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
    if (ratio < 4.5) bad.push('"' + node.textContent.slice(0, 30) + '" has contrast ' + ratio.toFixed(1));
  }
  return bad.join('; ');
}

async function releaseCards(chrome, where, size) {
  const page = await openSession(chrome, size, 'claude');
  const show = async (name, waits) => {
    await page.run(async (s, aws) => {
      uiConfig.isLocal = true;
      Object.assign(window.__server['list-sessions'], { releases: [s.row], aws_waits: aws });
      window.__server['release-get'] = { release: s.release };
      await refreshSessions();
      await loadRelease(s.row.id);
    }, releaseState(name), waits || []);
    await page.until(name, (headline) => document.querySelector('#detail-release .release-steps')
      && document.querySelector('#detail-release .release-headline').textContent === headline,
    waits ? 'Sign in to AWS to go on' : RELEASES[name].release.card.headline);
    await page.frames();
  };
  const wait = [{ profile: 'demo', state: 'signed_out', signed_in: false, message: 'AWS profile demo is signed out.', since: AT,
    signing_in: null, sign_in_error: null, sessions: [{ session_id: SESSION, session_name: 'api-retry-backoff',
      steps: ['Read the task count', 'Read the service log'], since: AT }] }];
  for (const theme of ['dark', 'light']) {
    await page.run((t) => {
      if (t === 'light') document.documentElement.dataset.theme = 'light';
      else delete document.documentElement.dataset.theme;
    }, theme);
    for (const name of Object.keys(RELEASES)) {
      await show(name, name === 'testing' ? wait : null);
      for (const open of [true, false]) {
        await page.run((o) => { if (releaseIsOpen() !== o) toggleReleaseCard(); }, open);
        await page.frames();
        const bad = await page.run(releaseCardProblems, false);
        check(where + ' ' + theme + ': the release card, ' + name + (open ? '' : ', closed') + ', fits and can be read', !bad, bad);
        if (open === (where === 'desktop')) await shot(page, where + '-release-' + name + '-' + theme);
      }
    }
    await show('approve_tag');
    await page.run(() => document.querySelector('#detail-release [data-offer="tag-1"]').click());
    await page.frames();
    const bad = await page.run(releaseDialogProblems);
    check(where + ' ' + theme + ': the dialog that tags fits, and opens on Cancel', !bad, bad);
    await shot(page, where + '-release-dialog-' + theme);
    await page.run(() => document.querySelector('.modal-dialog-backdrop .text-prompt-btn').click());
  }
  // Open, or on a desktop the short conversation fits and has nothing to scroll.
  await page.run(() => { if (!releaseIsOpen()) toggleReleaseCard(); });
  await page.frames();
  const scrolled = await page.run(() => {
    const card = document.getElementById('detail-release');
    const log = document.getElementById('agent-log');
    const top = card.getBoundingClientRect().top;
    log.scrollTop = 0;
    const from = log.scrollTop;
    log.scrollTop = log.scrollHeight;
    return { moved: log.scrollTop - from, card: card.getBoundingClientRect().top - top };
  });
  check(where + ': it stays while the conversation scrolls', scrolled.moved > 0 && scrolled.card === 0, JSON.stringify(scrolled));

  // Tab reaches everything on it, in order.
  await show('testing', wait);
  await page.run(() => { if (!releaseIsOpen()) toggleReleaseCard(); });
  const stops = await page.run(() => [...document.querySelectorAll('#detail-release a[href], #detail-release button, #release-body')]
    .filter((n) => { n.focus(); return document.activeElement === n && n.tabIndex === 0 && getComputedStyle(n).outlineStyle !== 'none'; })
    .map((n) => (n.id || n.textContent)));
  check(where + ': the keyboard reaches its links, its buttons and its details, and shows where it is',
    ['Less', 'Sign in on this Mac', 'Sign in from my phone', 'release-body', 'Release page', 'GitHub run', 'Tag v0.6.0']
      .every((name) => stops.includes(name)), stops.join(', '));

  // Dictating: the words so far take little of what is left to the conversation.
  const talk = await page.run(async (id) => {
    const d = agentComposerFor(id);
    const log = document.getElementById('agent-log');
    const before = log.clientHeight;
    dictationOffer = { available: true, needs_download: false };
    d.dictation = { state: 'listening', started: Date.now() - 83000, heard: 'The header overlaps the sidebar on my phone. '.repeat(9) };
    d.place.changed();
    const words = document.querySelector('#agent-composer .nb-mic-heard');
    const box = words.closest('.compose-box').getBoundingClientRect();
    const r = words.getBoundingClientRect();
    const out = { shown: r.height > 20, inside: r.left >= box.left && r.right <= box.right && box.bottom <= innerHeight,
      newest: words.scrollTop + words.clientHeight >= words.scrollHeight - 1, took: before - log.clientHeight };
    d.dictation = null;
    d.place.changed();
    return out;
  }, SESSION);
  check(where + ': the words you dictate show in the box, newest in view, and leave the log its room',
    talk.shown && talk.inside && talk.newest && talk.took <= 40, JSON.stringify(talk));

  // The same session in a terminal.
  await page.run(async (id) => {
    window.__server['list-sessions'].sessions[0].agent_runtime = 'terminal';
    window.__server['list-sessions'].aws_waits = [];
    await refreshSessions();
    showHome();
    await selectSession(id);
  }, SESSION);
  await show('deploying');
  const bad = await page.run(releaseCardProblems, true);
  check(where + ': a terminal session has the same card', !bad, bad);
  await shot(page, where + '-release-terminal');
  await page.close();
}

// ---------------------------------------------------------------------------
// Settings holds still once open: render() rebuilds its nodes on every click.
// ---------------------------------------------------------------------------
async function settings(chrome) {
  // Short enough that the menu and the sections scroll.
  const page = await chrome.open({ width: 1280, height: 400 });
  await page.run(async () => {
    window.__server['get-config'] = { config: '{}', dev_root: '/work' };
    await window.openSettings('general');
  });
  const first = await page.run(() => document.querySelector('.settings-modal').getAnimations().length);
  check('Settings slides in when it opens', first === 1, first + ' animations');
  await page.run(() => Promise.all(document.getAnimations().map((a) => a.finished.catch(() => {}))).then(() => true));

  const moved = await page.run(() => {
    const at = () => { const r = document.querySelector('.settings-modal').getBoundingClientRect(); return [r.left, r.top, r.width, r.height].join(); };
    const rail = () => document.querySelector('.settings-rail');
    const still = at();
    rail().scrollTop = 40;
    const out = rail().scrollTop === 40 ? [] : ['the menu does not scroll, so this proves nothing'];
    for (const tab of [...document.querySelectorAll('.settings-rail-item')].map((i) => i.dataset.tab).reverse()) {
      document.querySelector('.settings-rail-item[data-tab="' + tab + '"]').click();
      if (window.settingsActiveTab() !== tab) out.push(tab + ': did not open');
      if (at() !== still) out.push(tab + ': the window went from ' + still + ' to ' + at());
      if (document.querySelector('.settings-modal').getAnimations().length) out.push(tab + ': the window slides in again');
      if (rail().scrollTop !== 40) out.push(tab + ': the menu scrolled to ' + rail().scrollTop);
    }
    return out;
  });
  check('a click in the menu moves neither the window nor the menu', moved.length === 0, moved.join('\n       '));

  const scroll = await page.run(() => {
    const body = () => document.querySelector('.settings-body');
    window.setSettingsTab('notifications');
    body().scrollTop = 60;
    window.setSettingsTab('notifications');
    const same = body().scrollTop;
    window.setSettingsTab('general');
    return [same, body().scrollTop];
  });
  check('a redrawn section keeps its place, and another one starts at its top', scroll.join() === '60,0', scroll.join());

  const editor = await page.run(async () => {
    const press = (sel, text) => [...document.querySelectorAll(sel + ' button')].find((b) => text.test(b.textContent)).click();
    const count = () => {
      const o = document.querySelector('.settings-subform-overlay');
      return o.getAnimations().length + o.querySelector('.settings-modal').getAnimations().length;
    };
    window.setSettingsTab('jobs');
    press('.settings-body', /add job|new job/i);
    const opened = count();
    await Promise.all(document.getAnimations().map((a) => a.finished.catch(() => {})));
    press('.settings-subform-overlay', /add prompt/i);
    return [opened, count()];
  });
  check('the job editor slides in once, not again when it redraws', editor.join() === '2,0', editor.join());
  await shot(page, 'desktop-settings-editor');
  await page.close();
}

(async () => {
  const bin = findChrome();
  if (!bin) {
    const why = 'no Chrome found (set CROW_WEB_TEST_CHROME to one)';
    if (process.env.CI) { console.log('FAIL ' + why); process.exit(1); }
    console.log('SKIPPED: ' + why);
    return;
  }
  const chrome = await launch(bin);
  try {
    console.log('Opened tool rows:');
    for (const harness of ['claude', 'codex']) {
      await rows(chrome, 'desktop', DESKTOP, harness);
      await rows(chrome, 'phone', PHONE, harness);
    }
    console.log('The message box during a request:');
    for (const harness of ['claude', 'codex']) await composers(chrome, harness);
    console.log('The model switcher:');
    await modelMenu(chrome, 'desktop', DESKTOP);
    await modelMenu(chrome, 'phone', PHONE);
    console.log('Quick actions:');
    await quickActions(chrome, 'desktop', DESKTOP);
    await quickActions(chrome, 'phone', PHONE);
    console.log('The Scorecard’s Pipeline and Evals cards:');
    await scorecard(chrome, 'desktop', DESKTOP);
    await scorecard(chrome, 'phone', PHONE);
    console.log('The Merge train page:');
    await mergeTrain(chrome, 'desktop', DESKTOP);
    await mergeTrain(chrome, 'phone', PHONE);
    console.log('The Manager list:');
    await managerList(chrome, 'desktop', DESKTOP);
    await managerList(chrome, 'phone', PHONE);
    console.log('The Machines page:');
    await machinesPage(chrome, 'desktop', DESKTOP);
    await machinesPage(chrome, 'phone', PHONE);
    console.log('New:');
    await newBox(chrome, 'desktop', DESKTOP);
    await newBox(chrome, 'phone', PHONE);
    console.log('With the on-screen keyboard:');
    await Promise.all([
      newBoxKeyboard(chrome, 'phone', SAFARI, 380),
      newBoxKeyboard(chrome, 'phone-landscape', LANDSCAPE, 200),
      sessionKeyboard(chrome, 'phone', SAFARI, 380, []),
      sessionKeyboard(chrome, 'phone, approval', SAFARI, 380, approval('claude')),
      // A tall phone, where the header all but fits.
      sessionKeyboard(chrome, 'tall phone, approval', PHONE, 332, approval('claude')),
      sessionKeyboard(chrome, 'phone, question', SAFARI, 380, [question('claude', QUESTIONS)]),
      sessionKeyboard(chrome, 'phone-landscape', LANDSCAPE, 200, []),
      sessionAndroid(chrome),
      terminalKeyboard(chrome, 'phone', SAFARI, 380),
    ]);
    console.log('The release card:');
    await releaseCards(chrome, 'desktop', DESKTOP);
    await releaseCards(chrome, 'phone', PHONE);
    console.log('The CI chip:');
    await ciChips(chrome, 'desktop', DESKTOP);
    await ciChips(chrome, 'phone', PHONE);
    console.log('Settings:');
    await settings(chrome);
  } finally {
    await chrome.close();
  }
  console.log(failed ? `\n${failed} FAILED` : '\nAll passed');
  process.exitCode = failed ? 1 : 0;
})().catch((e) => { console.log('FATAL ' + (e && e.stack || e)); process.exit(1); });
