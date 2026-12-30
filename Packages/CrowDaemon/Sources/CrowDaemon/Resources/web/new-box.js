'use strict';
// Crow web UI — what New's one box will do, and how the agent runs (crow#1988).
//
// quick-spawn.js draws the box and sends it. This file decides, from the text
// and the pickers, which of six starts Start is:
//
//   task       plain text, with a repo        spawn-child
//   manager    plain text, with no repo       create-manager
//   issue      an issue link                  work-on-issue (wait)
//   cascade    /crow-cascade-epic <link>      work-on-issue (wait, cascade)
//   pr-review  a pull request link            start-review
//   pr-work    a pull request link, yours     spawn-child (pr_url)
//
// and says so in one line before Start is pressed. `start-preview` tells it
// what a link is (its title, its workspace, whether it is yours, the session
// that has it); `start-options`, which agents, models, efforts and modes there
// are. The options control under it is one row: agent, and behind it the
// model, effort and permission mode.

// The Repo select's "No repo" row. No folder is named with a slash.
const NEW_BOX_NO_REPO = '/manager';
const NEW_BOX_OPTIONS_KEY = 'crow.newBox.options';

// ---------------------------------------------------------------------------
// What the text is
// ---------------------------------------------------------------------------

// The text as a link, or null when it is a request in words. Only a text that
// is nothing but the link counts: "fix <link>" is a request that names one.
// `/crow-cascade-epic <issue link> [flags]` is that epic's cascade: the link,
// with `cascade` set and its `flags`.
// Returns { url, kind: 'issue' | 'pr' | 'other' }, and for a pull request
// `pull`, its own address: any of its tabs is the pull request. crowd's
// MCPSpawnURL knows the same tabs.
function newBoxLink(text) {
  const t = String(text || '').trim();
  const cascade = /^\/crow-cascade-epic\s+(\S+)(?:\s+([\s\S]+))?$/.exec(t);
  if (cascade) {
    const epic = newBoxLink(cascade[1]);
    return epic && epic.kind === 'issue' ? { url: epic.url, kind: 'issue', cascade: true, flags: cascade[2] || '' } : null;
  }
  if (!t || /\s/.test(t) || t.length > 2048) return null;
  // A bare Jira key.
  if (/^[A-Z][A-Z0-9]{1,19}-[0-9]+$/.test(t)) return { url: t, kind: 'issue' };
  let u;
  try { u = new URL(t); } catch (_) { return null; }
  if (u.protocol !== 'https:' && u.protocol !== 'http:') return null;
  const path = u.pathname.replace(/\/+$/, '');
  const pull = /^(\/[^/]+\/[^/]+\/pull\/[0-9]+)(\/(files|changes|commits|checks|conflicts)(\/[0-9A-Za-z]+(\.{2,3}[0-9A-Za-z]+)?)?)?$/.exec(path);
  if (pull) return { url: t, kind: 'pr', pull: u.origin + pull[1] };
  if (/^\/[^/]+\/[^/]+\/issues\/[0-9]+$/.test(path)
    || /\/-\/(issues|work_items)\/[0-9]+$/.test(path)
    || /^\/browse\/[A-Z][A-Z0-9]{1,19}-[0-9]+$/.test(path)) return { url: t, kind: 'issue' };
  if (/\/-\/merge_requests\/[0-9]+$/.test(path)) return { url: t, kind: 'other' };
  return null;
}

function newBoxIsURL(text) {
  return /^https?:\/\//i.test(text || '');
}

// The `start-preview` answer for the link in the draft now, or null.
function newBoxPreview(d) {
  const link = newBoxLink(d.text);
  return link && d.preview && d.preview.url === link.url ? d.preview : null;
}

// Which start this is, or null when the link is one Crow can't start from.
function newBoxMode(d) {
  const link = newBoxLink(d.text);
  if (!link) return d.manager ? 'manager' : 'task';
  if (link.cascade) return 'cascade';
  if (link.kind === 'issue') return 'issue';
  if (link.kind !== 'pr') return null;
  const answer = (newBoxPreview(d) || {}).answer || {};
  // Yours is worked on, someone else's is reviewed. Which of the two an
  // unknown author's is, you say.
  const picked = d.prAction && d.prAction.pull === link.pull ? d.prAction.action : null;
  if (picked && newBoxPRActions(d).includes(picked)) return 'pr-' + picked;
  return answer.mine === true ? 'pr-work' : 'pr-review';
}

// Review or Work on it, picked for the pull request in the draft. It is that
// pull request's, not its preview's: reading the link again keeps it.
function newBoxPickPRAction(d, action) {
  const link = newBoxLink(d.text);
  d.prAction = link && link.pull ? { pull: link.pull, action } : null;
}

// A start that didn't happen (`mode`) is back in the draft: what it was going
// to do with the pull request comes back too, unless you have picked since.
function newBoxRestorePRAction(d, mode) {
  const link = newBoxLink(d.text);
  if (!/^pr-/.test(mode) || !link || (d.prAction && d.prAction.pull === link.pull)) return;
  newBoxPickPRAction(d, mode.slice(3));
}

// What a pull request link offers: Review, or Work on it when it is yours
// (and Review too where the workspace reviews your own).
function newBoxPRActions(d) {
  const p = newBoxPreview(d);
  const answer = (p && p.answer) || {};
  if (answer.mine === true) return answer.self_review ? ['work', 'review'] : ['work'];
  if (answer.mine === false) return ['review'];
  return p && p.state !== 'loading' ? ['review', 'work'] : [];
}

// A ticket link as it is compared: case, a query, a fragment and a trailing
// slash don't count.
function newBoxTicketKey(url) {
  return String(url || '').toLowerCase().replace(/[?#].*$/, '').replace(/\/+$/, '');
}

// The session that runs this epic's cascade, or null. A finished one counts
// too, when no open one does: its worktree is still there, so crowd would
// refuse a second.
function newBoxCascadeSession(url) {
  const key = newBoxTicketKey(url);
  const all = (typeof sessions !== 'undefined' ? sessions : [])
    .filter((s) => s.is_cascade && s.ticket_url && newBoxTicketKey(s.ticket_url) === key);
  return all.find((s) => s.status !== 'completed' && s.status !== 'archived') || all[0] || null;
}

// The session that already has the link and that Start would only repeat: Start
// opens it instead. A review of a pull request your own session holds is not a
// repeat.
function newBoxHolder(d) {
  const answer = (newBoxPreview(d) || {}).answer;
  if (newBoxMode(d) === 'cascade') return newBoxCascadeSession((answer && answer.url) || newBoxLink(d.text).url);
  const s = answer && answer.session;
  if (!s || !s.id) return null;
  return newBoxMode(d) === 'pr-review' && s.kind !== 'review' ? null : s;
}

function newBoxLinkName(d) {
  const answer = (newBoxPreview(d) || {}).answer || {};
  const link = newBoxLink(d.text) || {};
  let name = link.url || '';
  if (answer.repo && answer.number) name = answer.repo + '#' + answer.number;
  else {
    const m = /^https?:\/\/[^/]+\/(.+?)\/(?:-\/)?(?:issues|work_items|pull)\/([0-9]+)/.exec(name)
      || /\/browse\/([A-Z0-9]+-[0-9]+)/.exec(name);
    if (m) name = m[2] ? m[1] + '#' + m[2] : m[1];
  }
  return name + (answer.title ? ' “' + answer.title + '”' : '');
}

// Whether this start has a remembered model, effort or mode that can't be
// checked yet, because crowd hasn't said what each agent takes. Sending the
// start without it would run the agent some other way than you picked.
function newBoxChoiceHeld(d, mode) {
  if (d.options || d.elsewhere || !d.choices) return false;
  const { agent, byAgent, modes } = d.choices;
  // A review takes them only once you name its agent.
  if (mode === 'pr-review' && !agent) return false;
  if (modes[newBoxKind(mode)]) return true;
  // With none picked, whose choices apply is crowd's to say too, but for a
  // session with no ticket.
  const known = agent || (mode === 'task' || mode === 'pr-work' ? newBoxDefaultAgent(d, mode) : null);
  return (known ? [byAgent[known]] : Object.values(byAgent)).some((own) => own && (own.model || own.effort));
}

// The one line under the box: what Start will do. { text, problem, waiting }.
// `waiting` holds Start back: a pull request's link isn't known to be yours or
// not until crowd answers, nor is a Jira key's address, nor what the agent you
// picked takes.
function newBoxPlan(d) {
  const dictating = dictationPlan(d);
  if (dictating) return dictating;
  const mode = newBoxMode(d);
  const p = newBoxPreview(d);
  const answer = (p && p.answer) || {};
  const agent = newBoxAgentName(d, mode);
  const holder = newBoxHolder(d);
  const link = newBoxLink(d.text);
  if (mode === null) {
    return { text: answer.problem || 'Crow can’t start from a merge request link. Paste the issue it closes.', problem: true, blocked: true };
  }
  const files = newBoxFileCount(d);
  if (newBoxRecordingNow(d)) return { text: 'Recording your screen. Stop it to start with it.', waiting: true };
  if (newBoxFilesUploading(d)) return { text: 'Attaching ' + newBoxFilesText(d) + '…', waiting: true };
  // These starts have no first message of yours for a file to go with.
  if (files && (holder || mode === 'issue' || mode === 'cascade' || (mode === 'pr-review' && answer.kind))) {
    return {
      text: 'Attached files don’t go with this link. Remove them, or say what you want done in words.',
      problem: true, blocked: true,
    };
  }
  if (files && d.elsewhere) {
    return {
      text: 'Attached files are on this machine only. Pick This machine as the host, or remove them.',
      problem: true, blocked: true,
    };
  }
  if (holder) {
    return { text: newBoxLinkName(d) + ' already has a session, ' + holder.name + '. Start opens it.' };
  }
  const isKey = !!link && link.kind === 'issue' && !newBoxIsURL(link.url);
  if (link && (link.kind === 'pr' || isKey) && (!p || p.state === 'loading')) {
    return { text: 'Looking at ' + newBoxLinkName(d) + '…', waiting: true };
  }
  // A start takes the ticket's address, and only crowd knows a key's.
  if (isKey && !newBoxIsURL(answer.url)) {
    const why = p.state === 'error' ? 'Crow couldn’t look ' + link.url + ' up: ' + p.error + '.'
      : answer.problem || 'Crow doesn’t know which Jira site ' + link.url + ' is on.';
    return { text: why + ' Paste the ticket’s link instead.', problem: true, blocked: true };
  }
  if (answer.kind === 'unsupported') return { text: answer.problem || 'Crow can’t start from this link.', problem: true, blocked: true };
  if (newBoxChoiceHeld(d, mode)) {
    return d.optionsError
      ? { text: d.optionsError + '. Start waits for them, so it doesn’t drop the model, effort or permission mode you picked.', problem: true, waiting: true }
      : { text: 'Checking the model, effort or permission mode you picked…', waiting: true };
  }
  // What a read couldn't say is worth knowing, and doesn't stop a start:
  // crowd checks again, and says so if it can't.
  const caveat = p && p.state === 'error' ? ' Crow couldn’t check the link first: ' + p.error + '.'
    : answer.problem ? ' ' + answer.problem : '';
  const where = answer.workspace ? ' in ' + answer.workspace : '';
  if (mode === 'issue') {
    return {
      text: 'Starts a ' + agent + ' session on ' + newBoxLinkName(d) + where + '.'
        + (answer.clones_repo ? ' It clones ' + answer.repo + ' first.' : '')
        + (answer.state === 'closed' ? ' The issue is closed.' : '') + caveat,
      problem: !!caveat,
    };
  }
  if (mode === 'cascade') {
    return {
      text: 'Starts a ' + agent + ' session that cascades ' + newBoxLinkName(d) + where
        + ': a child session per sub-ticket, and the next wave once this one’s pull requests merge.'
        + (answer.clones_repo ? ' It clones ' + answer.repo + ' first.' : '')
        + (answer.state === 'closed' ? ' The epic is closed.' : '') + caveat,
      problem: !!caveat,
    };
  }
  if (mode === 'pr-review') {
    return {
      text: 'Reviews ' + newBoxLinkName(d) + (answer.author ? ' by ' + answer.author : '') + ' with ' + agent + '.' + caveat,
      problem: !!caveat,
    };
  }
  if (mode === 'pr-work') {
    return {
      text: 'Starts a ' + agent + ' session on ' + (answer.mine ? 'your pull request ' : '') + newBoxLinkName(d)
        + ', on its branch' + (files ? ', with ' + newBoxFilesText(d) : '') + '.' + caveat,
      problem: !!caveat,
    };
  }
  if (mode === 'manager') {
    return {
      text: 'Starts a ' + agent + ' Manager' + (d.workspace ? ' in ' + d.workspace : '')
        + (d.text.trim() ? ' with this' + (files ? ' and ' + newBoxFilesText(d) : '') + ' as its first message.'
          : files ? ' with ' + newBoxFilesText(d) + ' as its first message.' : '. It waits for your first message.'),
    };
  }
  if (!d.text.trim() && files) return { text: 'Say what you want done with ' + newBoxFilesText(d) + '.' };
  if (!d.text.trim()) return { text: 'Say what you want done, or paste an issue or pull request link.' };
  return {
    text: 'Starts a ' + agent + ' session' + (d.repo ? ' in ' + d.repo : '') + ' on a new branch, with this'
      + (files ? ' and ' + newBoxFilesText(d) : '') + ' as its first message.',
  };
}

// Ask what the link in the draft is. `changed()` draws the answer.
let newBoxPreviewTimer = null;
function newBoxCheckLink(d, changed) {
  const link = newBoxLink(d.text);
  if (!link) {
    clearTimeout(newBoxPreviewTimer);
    d.preview = null;
    d.prAction = null;
    return;
  }
  if (d.preview && d.preview.url === link.url) return;
  const preview = { url: link.url, state: 'loading', answer: null, error: '' };
  d.preview = preview;
  if (d.prAction && d.prAction.pull !== link.pull) d.prAction = null;
  clearTimeout(newBoxPreviewTimer);
  // A pasted link is whole at once; one being typed settles first.
  newBoxPreviewTimer = setTimeout(async () => {
    if (d.preview !== preview) return;
    try {
      preview.answer = (await rpc('start-preview', { url: link.url })) || {};
      preview.state = 'ready';
    } catch (e) {
      preview.state = 'error';
      preview.error = (e && e.message) || String(e);
    }
    if (d.preview === preview) changed();
  }, 200);
}

// ---------------------------------------------------------------------------
// How the agent runs
// ---------------------------------------------------------------------------

// The remembered choice: { agent, byAgent: { <kind>: { model, effort } }, modes:
// { work | manager | review: <mode> } }. An agent is null for the configured
// one. The permission mode is kept per kind of session: one picked for a
// session you watch is not one you picked for a review.
function newBoxChoices() {
  try {
    const v = JSON.parse(localStorage.getItem(NEW_BOX_OPTIONS_KEY) || 'null');
    if (v && typeof v === 'object') {
      return { agent: v.agent || null, byAgent: v.byAgent || {}, modes: v.modes || {} };
    }
  } catch (_) { /* unreadable: none */ }
  return { agent: null, byAgent: {}, modes: {} };
}

function newBoxSaveChoices(c) {
  try { localStorage.setItem(NEW_BOX_OPTIONS_KEY, JSON.stringify(c)); } catch (_) { /* private mode */ }
}

// The kind of session a start makes, as crowd's defaults and modes name it.
function newBoxKind(mode) {
  return mode === 'manager' ? 'manager' : mode === 'pr-review' ? 'review' : 'work';
}

function newBoxAgentRow(d, kind) {
  return ((d.options && d.options.agents) || []).find((a) => a.kind === kind) || null;
}

// The agent a start with none picked runs. A session with no ticket is Claude
// Code's unless you say otherwise; the rest follow Settings.
function newBoxDefaultAgent(d, mode) {
  if (mode === 'task' || mode === 'pr-work') return 'claude-code';
  const own = d.options && d.options.defaults && d.options.defaults[newBoxKind(mode)];
  return (own && own.agent) || 'claude-code';
}

const NEW_BOX_AGENT_NAMES = {
  'claude-code': 'Claude', codex: 'Codex', cursor: 'Cursor', opencode: 'OpenCode', antigravity: 'Antigravity',
  grok: 'Grok', muse: 'Muse',
};

function newBoxAgentName(d, mode) {
  const kind = (d.choices && d.choices.agent) || newBoxDefaultAgent(d, mode);
  return NEW_BOX_AGENT_NAMES[kind] || kind;
}

// Everything the options control shows for this start, and what Start sends.
// `sdk`: the session runs on the SDK runtime, which is what takes a model, an
// effort and a mode.
function newBoxOptions(d) {
  const mode = newBoxMode(d) || 'task';
  const kind = newBoxKind(mode);
  const picked = d.choices.agent;
  const agent = picked || newBoxDefaultAgent(d, mode);
  const row = newBoxAgentRow(d, agent);
  const noTicket = mode === 'task' || mode === 'pr-work';
  const runtime = !row ? null : noTicket ? (row.sdk_problem ? null : 'sdk') : row[kind + '_runtime'];
  // Another machine starts it its own way.
  const elsewhere = !!d.elsewhere;
  // The reviewer Crow picks can depend on who wrote the pull request, so its
  // options wait for you to name it.
  const sdk = runtime === 'sdk' && !elsewhere && !(mode === 'pr-review' && !picked);
  const own = d.choices.byAgent[agent] || {};
  const models = (row && row.models) || [];
  const model = own.model || null;
  const modelRow = model ? models.find((m) => m.value === model) || null : null;
  const efforts = modelRow ? modelRow.supported_effort_levels || [] : (row && row.effort_levels) || [];
  const effort = own.effort && efforts.includes(own.effort) ? own.effort : null;
  // An OpenCode Manager has Auto only by the operator's choice (crow#2039), so
  // a Manager's modes are their own.
  const offered = (row && ((kind === 'manager' && row.manager_permission_modes) || row.permission_modes)) || [];
  const modes = offered.filter((m) => (kind === 'work' || m.value !== 'plan')
    && !(m.value === 'auto' && agent === 'claude-code' && modelRow && !modelRow.supports_auto_mode));
  const chosenMode = d.choices.modes[kind];
  const permission = chosenMode && modes.some((m) => m.value === chosenMode) ? chosenMode : null;
  return { mode, kind, picked, agent, row, runtime, sdk, elsewhere, models, model, efforts, effort, modes, permission };
}

// The params the choice adds to the start.
function newBoxOptionParams(d) {
  const o = newBoxOptions(d);
  const out = {};
  if (o.elsewhere) {
    // `create-manager` reads the agent to choose a machine; `spawn-child`
    // refuses it for another one.
    if (o.mode === 'manager' && o.picked) out.agent_kind = o.agent;
    return out;
  }
  if (o.sdk) {
    if (o.model) out.model = o.model;
    if (o.effort) out.effort = o.effort;
    if (o.permission) out.permission_mode = o.permission;
  }
  // A model is one agent's: with it, the agent is named too.
  if (o.picked || out.model || out.effort) out.agent_kind = o.agent;
  return out;
}

// Another machine takes none of these, so Automatic keeps a Manager that has
// one on this machine.
function newBoxStaysHere(params) {
  return !!(params.model || params.effort || params.permission_mode || params.attachments);
}

function newBoxModeLabel(o, value) {
  const m = o.modes.find((x) => x.value === value);
  return (m && m.label) || value;
}

function newBoxModelLabel(o, value) {
  const m = o.models.find((x) => x.value === value);
  return (m && m.display_name) || value;
}

// "Codex · GPT-6 · High · Auto": only what you picked, after the agent.
function newBoxOptionsSummary(d) {
  const o = newBoxOptions(d);
  const parts = [newBoxAgentName(d, o.mode)];
  if (o.sdk) {
    if (o.model) parts.push(newBoxModelLabel(o, o.model));
    if (o.effort) parts.push(newBoxEffortLabel(o.effort));
    if (o.permission) parts.push(newBoxModeLabel(o, o.permission));
  }
  return parts.join(' · ');
}

function newBoxEffortLabel(v) {
  return v === 'xhigh' ? 'Extra high' : v.charAt(0).toUpperCase() + v.slice(1);
}

// Why the agent picked can't start this here, or ''.
function newBoxAgentProblem(d) {
  const o = newBoxOptions(d);
  if (!o.row || o.elsewhere) return '';
  const name = o.row.name || newBoxAgentName(d, o.mode);
  if (o.row.available === false && o.runtime !== 'sdk') return name + ' isn’t installed on this machine.';
  if ((o.mode === 'task' || o.mode === 'pr-work') && o.row.sdk_problem) return o.row.sdk_problem;
  return '';
}

// The control: a disclosure whose summary is the choice. `changed()` redraws
// the box, whose plan line names the agent.
function newBoxOptionsControl(d, changed) {
  const box = el('details', 'nb-options');
  const summary = el('summary', 'nb-options-summary');
  summary.append(el('span', 'qs-label', 'Agent'), el('span', 'nb-options-value'));
  box.appendChild(summary);
  const grid = el('div', 'nb-options-grid');
  const field = (label, cls) => {
    const row = el('label', 'qs-field');
    row.appendChild(el('span', 'qs-label', label));
    const select = el('select', 'text-prompt-input ' + cls);
    select.setAttribute('aria-label', label);
    row.appendChild(select);
    grid.appendChild(row);
    return select;
  };
  const agent = field('Agent', 'nb-agent');
  const model = field('Model', 'nb-model');
  const effort = field('Effort', 'nb-effort');
  const mode = field('Permission mode', 'nb-mode');
  box.appendChild(grid);
  box.appendChild(el('div', 'nb-options-note'));
  const pick = (change) => () => {
    change();
    newBoxSaveChoices(d.choices);
    changed();
  };
  const forAgent = () => {
    const kind = newBoxOptions(d).agent;
    return (d.choices.byAgent[kind] = d.choices.byAgent[kind] || {});
  };
  agent.onchange = pick(() => { d.choices.agent = agent.value || null; });
  model.onchange = pick(() => { forAgent().model = model.value || null; });
  effort.onchange = pick(() => { forAgent().effort = effort.value || null; });
  mode.onchange = pick(() => { d.choices.modes[newBoxOptions(d).kind] = mode.value || null; });
  return box;
}

function newBoxFill(select, options, value, disabled) {
  const sig = JSON.stringify(options);
  if (select.__sig !== sig) {
    select.__sig = sig;
    select.replaceChildren();
    for (const o of options) {
      const opt = el('option', null, o.label);
      opt.value = o.value;
      if (o.title) opt.title = o.title;
      if (o.disabled) opt.disabled = true;
      select.appendChild(opt);
    }
  }
  select.value = value || '';
  select.disabled = !!disabled;
}

function newBoxSyncOptions(box, d) {
  const o = newBoxOptions(d);
  const busy = !!d.busy;
  box.querySelector('.nb-options-value').textContent = newBoxOptionsSummary(d);
  const fallback = newBoxDefaultAgent(d, o.mode);
  const rows = (d.options && d.options.agents) || [];
  newBoxFill(box.querySelector('.nb-agent'), [
    { value: '', label: 'Default (' + (NEW_BOX_AGENT_NAMES[fallback] || fallback) + ')' },
  ].concat(rows.map((a) => {
    const missing = a.available === false && !!a.sdk_problem;
    return {
      value: a.kind, label: (NEW_BOX_AGENT_NAMES[a.kind] || a.name || a.kind) + (missing ? ' (not installed)' : ''),
      disabled: missing, title: missing && typeof agentUnavailableHint === 'function' ? agentUnavailableHint(a) : '',
    };
  })), o.picked, busy);
  const off = busy || !o.sdk;
  // A model remembered from a list this crowd no longer gives stays yours.
  const models = o.models.filter((m) => m.value !== 'default');
  const listed = !o.model || models.some((m) => m.value === o.model);
  newBoxFill(box.querySelector('.nb-model'), [{ value: '', label: 'Default' }]
    .concat(models.map((m) => ({ value: m.value, label: m.display_name || m.value, title: m.description || '' })))
    .concat(listed ? [] : [{ value: o.model, label: o.model }]), o.sdk ? o.model : null, off);
  newBoxFill(box.querySelector('.nb-effort'), [{ value: '', label: 'Default' }]
    .concat(o.efforts.map((v) => ({ value: v, label: newBoxEffortLabel(v) }))), o.sdk ? o.effort : null,
  off || !o.efforts.length);
  const own = d.options && d.options.defaults && d.options.defaults[o.kind];
  // OpenCode, Grok Build and Antigravity have no Auto of their own: a session whose settings ask for it
  // starts in Ask. A Manager's row says which mode one of its agent starts in.
  const manager = o.kind === 'manager' ? o.row : null;
  const rowModes = (manager && manager.manager_permission_modes) || (o.row && o.row.permission_modes) || [];
  const asked = (manager && manager.manager_permission_mode) || (own && own.permission_mode);
  const ownMode = asked && rowModes.length && !rowModes.some((m) => m.value === asked) ? 'default' : asked;
  const ownLabel = ownMode && ((rowModes.find((m) => m.value === ownMode) || {}).label || ownMode);
  newBoxFill(box.querySelector('.nb-mode'), [{ value: '', label: 'Default' + (ownLabel ? ' (' + ownLabel + ')' : '') }]
    .concat(o.modes.map((m) => ({ value: m.value, label: m.label || m.value, title: m.description || '' }))),
  o.sdk ? o.permission : null, off);
  const permission = o.sdk && o.permission ? o.modes.find((m) => m.value === o.permission) : null;
  let note = '';
  if (o.elsewhere) note = 'Another machine starts it with its own agent, model, effort and mode.';
  else if (!d.options) note = d.optionsError || 'Loading…';
  else if (o.mode === 'pr-review' && !o.picked) note = 'Pick an agent to choose its model, effort and mode.';
  else if (!o.sdk && !newBoxAgentProblem(d)) {
    note = 'This starts in a terminal, where the model, effort and mode are the agent’s own settings.';
  } else if (permission) note = permission.description || '';
  const noteEl = box.querySelector('.nb-options-note');
  noteEl.textContent = note;
  noteEl.hidden = !note;
}
