'use strict';
// Crow web UI — approvals and questions in the SDK session view (crow#1630).
// agent-view.js holds the open session's requests (`view.requests`, the
// pending ones, and `view.resolved`, the ones it saw settle); this file draws
// them and answers them.
//
//   - An approval is a row in the timeline, in place of its tool call
//     ("Command approval", "File change approval", …), showing the full
//     request. A bar above the composer repeats the oldest pending one with
//     its buttons, so it can be answered without scrolling.
//   - The card is drawn from the request's kind (command, file change, file
//     read, MCP server request, permission) and the tool call it is about,
//     read by the session's harness (crow#1873). Claude's cards read its
//     tools by name, as they did before; any other harness's read the
//     contract's fields by kind: a command and its directory, a file
//     change's diff, an MCP server's message, else the input as JSON.
//   - Buttons: Decline and Approve, and a "…" menu with "Always allow this
//     session" (only where the request offers it) and Cancel. A plan
//     (Claude's ExitPlanMode, Grok Build's exit_plan_mode) gets Keep planning
//     and Approve. Each click sends
//     a fresh command id through `approve`; crowd and the runner apply an id
//     once.
//   - While a live approval is pending, sending from the composer declines it
//     with the text as feedback, unless the request says a decline carries
//     none (`supports_feedback: false`).
//   - A question is a panel above the composer, one question at a time; the
//     composer's text is that question's own answer, and its send button
//     steps through them. A question whose runner is gone (`message`) is
//     answered with an ordinary message, or dismissed.
//   - Once a request settles, anywhere, its row shows the outcome.
//
// It shares nothing with chat.js: the terminal sessions' question card stays
// as it is.

// ---------------------------------------------------------------------------
// State that outlives a render
// ---------------------------------------------------------------------------

// request_id → { commandId, decision } while an answer is in flight.
const agentResponding = new Map();
// request_id → the last error answering it.
const agentRequestErrors = new Map();
// request_id → { index, picks: {qid: [label]}, typed: {qid: text} }.
const agentQuestionDrafts = new Map();
// session id → Map(request_id → 'sent' | 'dismissed'): questions answered by
// message or put away here. crowd still holds them as pending.
const agentDismissed = new Map();
// The pending auto-advance after a single-select pick.
let agentAdvanceTimer = null;
// How long a single-select pick shows before the next question.
const AGENT_ADVANCE_MS = 200;

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

const AGENT_REQUEST_TITLES = {
  command: 'Command approval',
  file_change: 'File change approval',
  file_read: 'File read approval',
  mcp_elicitation: 'MCP server request',
};
// Claude's tools whose `permission` requests read as their own kind.
const AGENT_TOOL_REQUEST_KIND = {
  Bash: 'command',
  Edit: 'file_change', MultiEdit: 'file_change', Write: 'file_change', NotebookEdit: 'file_change',
  Read: 'file_read', Grep: 'file_read', Glob: 'file_read',
};
// The request kind a tool call's kind asks as.
const AGENT_TOOL_KIND_REQUEST = { command: 'command', file_change: 'file_change', file_read: 'file_read', search: 'file_read' };

// Whether the session's harness reads its tools by Claude's names: a session
// whose harness isn't known yet is Claude's (agent-tools.js agentToolReader).
function agentRequestIsClaude(harness) {
  const h = harness === undefined && typeof agentCurrentHarness === 'function' ? agentCurrentHarness() : harness;
  return !h || h === 'claude';
}

function agentIsQuestion(req) { return !!req && req.kind === 'user_input'; }
// A plan to approve: Claude's ExitPlanMode, whose call carries the plan, or
// Grok Build's exit_plan_mode, whose request does (crow#2042). Codex has no
// plan request yet (#1639).
function agentIsPlan(req, harness) {
  return !!req && req.tool_name === (agentRequestIsClaude(harness) ? 'ExitPlanMode' : 'exit_plan_mode');
}

// The kind a request's card draws as: its own, or for a `permission` the
// kind of the tool call it is about (by Claude's tool names in a Claude
// session, else by the call's `tool_kind`).
function agentRequestKind(req, item, harness) {
  const kind = req && typeof req.kind === 'string' && req.kind ? req.kind : 'permission';
  if (kind !== 'permission') return kind;
  if (agentRequestIsClaude(harness)) return AGENT_TOOL_REQUEST_KIND[req.tool_name] || kind;
  return (item && AGENT_TOOL_KIND_REQUEST[item.tool_kind]) || kind;
}

// "Command approval", "File change approval", "File read approval", "MCP
// server request", "Plan approval", "Permission request" for a harness's
// request for permissions about no call (Codex's), else "Tool approval".
function agentRequestTitle(req, item, harness) {
  if (!req) return 'Tool approval';
  if (agentIsQuestion(req)) return 'Question';
  if (agentIsPlan(req, harness)) return 'Plan approval';
  const kind = agentRequestKind(req, item, harness);
  if (kind === 'permission' && !item && !agentRequestIsClaude(harness)) return 'Permission request';
  return AGENT_REQUEST_TITLES[kind] || 'Tool approval';
}

// Whether the runner that asked still waits for the answer.
function agentRequestLive(req) {
  const cap = req && req.response_capability;
  return !!cap && cap.type === 'live';
}

// Whether a decline can carry text for the agent: unless the request says it
// can't.
function agentRequestTakesFeedback(req) {
  const cap = req && req.response_capability;
  return !(cap && cap.supports_feedback === false);
}

// The decisions to offer. Left out, a request offers accept and decline. A
// form with fields is also accepted with its answers, though one that needs
// them offers no one-click accept (codex-requests.mjs, crow#1873).
function agentOfferedDecisions(req) {
  const offered = req && Array.isArray(req.offered_decisions) ? req.offered_decisions : ['accept', 'decline'];
  const out = offered.filter((d) => ['accept', 'accept_for_session', 'decline', 'cancel'].includes(d));
  if (agentRequestIsForm(req) && !out.includes('accept')) out.push('accept');
  return out;
}

// An MCP server's form: an elicitation that asks questions (its fields).
function agentRequestIsForm(req) {
  return !!req && req.kind === 'mcp_elicitation' && Array.isArray(req.questions) && req.questions.length > 0;
}

// How a settled request reads: "Approved", "Always allowed", "Declined",
// "Cancelled", "Answered", "Expired".
function agentRequestOutcome(req) {
  if (!req) return '';
  if (req.status === 'expired') return 'Expired';
  if (req.status === 'cancelled') return 'Cancelled';
  if (req.status !== 'resolved') return '';
  if (agentIsQuestion(req) || req.answers) return 'Answered';
  switch (req.decision) {
    case 'accept': return 'Approved';
    case 'accept_for_session': return 'Always allowed';
    case 'decline': return 'Declined';
    case 'cancel': return 'Cancelled';
    default: return 'Answered';
  }
}

// Oldest first.
function agentSortRequests(list) {
  return list.slice().sort((a, b) => String(a.created_at || '').localeCompare(String(b.created_at || ''))
    || String(a.request_id).localeCompare(String(b.request_id)));
}

function agentPendingApprovals(view) {
  if (!view) return [];
  return agentSortRequests([...view.requests.values()]
    .filter((r) => r && r.status === 'pending' && !agentIsQuestion(r)));
}

function agentDismissedFor(sessionId) {
  let m = agentDismissed.get(sessionId);
  if (!m) { m = new Map(); agentDismissed.set(sessionId, m); }
  return m;
}

// The oldest open question this view can show: live, or answerable by
// message, and not put away here.
function agentActiveQuestion(view) {
  if (!view) return null;
  const gone = agentDismissed.get(view.sessionId);
  const open = agentSortRequests([...view.requests.values()].filter((r) => r && r.status === 'pending'
    && agentIsQuestion(r) && Array.isArray(r.questions) && r.questions.length
    && (agentRequestLive(r) || (r.response_capability && r.response_capability.type === 'message'))
    && !(gone && gone.has(r.request_id))));
  return open[0] || null;
}

// What the composer does now: decline the oldest live approval with
// feedback (when a decline can carry it), answer the open question, or send
// a message.
function agentComposerState(view) {
  if (!view) return { mode: 'message' };
  const live = agentPendingApprovals(view).filter(agentRequestLive);
  if (live.length && agentRequestTakesFeedback(live[0])) return { mode: 'approval', request: live[0] };
  const q = agentActiveQuestion(view);
  if (q) return { mode: 'question', request: q };
  return { mode: 'message' };
}

function agentNewCommandId() {
  const c = typeof crypto !== 'undefined' ? crypto : (typeof window !== 'undefined' ? window.crypto : null);
  if (c && typeof c.randomUUID === 'function') return c.randomUUID();
  const bytes = new Uint8Array(16);
  if (c && typeof c.getRandomValues === 'function') c.getRandomValues(bytes);
  else for (let i = 0; i < 16; i++) bytes[i] = Math.floor(Math.random() * 256);
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = [...bytes].map((b) => b.toString(16).padStart(2, '0')).join('');
  return hex.slice(0, 8) + '-' + hex.slice(8, 12) + '-' + hex.slice(12, 16) + '-' + hex.slice(16, 20) + '-' + hex.slice(20);
}

// ---------------------------------------------------------------------------
// Questions: the draft, its answers, the message fallback
// ---------------------------------------------------------------------------

function agentQuestionDraft(req) {
  let d = agentQuestionDrafts.get(req.request_id);
  if (!d) { d = { index: 0, picks: {}, typed: {} }; agentQuestionDrafts.set(req.request_id, d); }
  const n = req.questions.length;
  if (d.index >= n) d.index = n - 1;
  if (d.index < 0) d.index = 0;
  return d;
}

// The answer to one question as labels: the typed text replaces a
// single-select pick, and joins a multi-select's picks.
function agentQuestionLabels(q, draft) {
  const typed = String((draft.typed && draft.typed[q.id]) || '').trim();
  const picks = (draft.picks && draft.picks[q.id]) || [];
  if (!q.multi_select) return typed ? [typed] : picks.slice(0, 1);
  return typed ? picks.concat([typed]) : picks.slice();
}

function agentQuestionAnswered(q, draft) {
  return agentQuestionLabels(q, draft).length > 0;
}

// `answer-question`'s answers: one {selected, other} per question, in order.
function agentQuestionAnswers(req, draft) {
  return req.questions.map((q) => {
    const typed = String((draft.typed && draft.typed[q.id]) || '').trim();
    const options = Array.isArray(q.options) ? q.options : [];
    const picks = (draft.picks && draft.picks[q.id]) || [];
    const selected = picks.map((label) => options.findIndex((o) => o.label === label)).filter((i) => i >= 0);
    if (!q.multi_select) return typed ? { selected: [], other: typed } : { selected: selected.slice(0, 1) };
    const a = { selected };
    if (typed) a.other = typed;
    return a;
  });
}

// The message a `message` question is answered with: "<header>: <answer>",
// one line per question, a multi-select's labels joined by ", ".
function agentQuestionMessage(req, draft) {
  return req.questions.map((q) => {
    const label = String(q.header || '').trim() || q.question;
    return label + ': ' + agentQuestionLabels(q, draft).join(', ');
  }).join('\n');
}

// ---------------------------------------------------------------------------
// Timeline: a request's tool call draws as a `request` row
// ---------------------------------------------------------------------------

// Wrappers by tool item, so an unchanged pair keeps its identity (the row's
// signature) across renders.
const agentRequestWrappers = new WeakMap();

// The view's entries with each tool call that has a request in this view
// replaced by a `request` entry: pending, or settled while the view watched.
// A subagent's calls keep their `parent_item_id`, so their cards draw in its
// thread (crow#1629). A subagent's launch is a card only while its request
// is pending: once settled, it is the subagent's row again. A request with no
// call in the view gets a `request` entry of its own (agentWithLooseRequests).
function agentRequestEntries(view, entries) {
  if (!view) return entries;
  const calls = new Set();
  for (const e of entries) if (e && e.kind === 'tool_call') calls.add(e.item_id);
  const byItem = new Map();
  const loose = new Map();
  for (const r of [...(view.resolved ? view.resolved.values() : []), ...view.requests.values()]) {
    if (!r) continue;
    if (r.item_id && calls.has(r.item_id)) byItem.set(r.item_id, r);
    // A settled request about a call the view doesn't hold (it started over
    // from a later snapshot, or the call is on a page not loaded) has no row
    // of its own: its call's row draws it once the call loads. One about no
    // call has, and so has an open one (crow#1873 review).
    else if (!r.item_id || r.status === 'pending') loose.set(r.request_id, r);
  }
  if (!byItem.size && !loose.size) return entries;
  const gone = agentDismissed.get(view.sessionId);
  const out = !byItem.size ? entries : agentRequestCards(entries, byItem, gone);
  return loose.size ? agentWithLooseRequests(out, [...loose.values()], gone) : out;
}

function agentRequestCards(entries, byItem, gone) {
  return entries.map((item) => {
    if (!item || item.kind !== 'tool_call') return item;
    const req = byItem.get(item.item_id);
    if (!req) return item;
    if (req.status !== 'pending' && typeof agentLaunchesSubagent === 'function' && agentLaunchesSubagent(item)) {
      return item;
    }
    const local = gone && gone.get(req.request_id);
    let held = agentRequestWrappers.get(item);
    if (!held || held.request !== req || held.local !== local) {
      held = {
        request: req, local,
        entry: {
          item_id: item.item_id, turn_id: item.turn_id, parent_item_id: item.parent_item_id || null,
          kind: 'request', status: item.status,
          started_at: item.started_at, completed_at: item.completed_at, request: req, tool: item, local,
        },
      };
      agentRequestWrappers.set(item, held);
    }
    return held.entry;
  });
}

// Entries of requests with no call in the view, by request, so an unchanged
// one keeps its identity (the row's signature).
const agentLooseRequestWrappers = new WeakMap();

// `entries` with a `request` entry for each request in `loose`, which names
// no call the view holds (crow#1873): Codex's permission request has no item,
// nor has an MCP server's request when no call of its is running, nor a
// question Codex asks. Each goes where it was opened, before the first entry
// that started later, in its turn, in the main thread: its card, its form
// and, once settled, its outcome draw as a call's do.
function agentWithLooseRequests(entries, loose, gone) {
  const out = entries.slice();
  // Each entry's start, read once per render.
  const times = out.map((e) => agentTime(e && (e.started_at || e.completed_at)));
  for (const req of agentSortRequests(loose)) {
    const local = gone && gone.get(req.request_id);
    let held = agentLooseRequestWrappers.get(req);
    if (!held || held.local !== local) {
      const pending = req.status === 'pending';
      held = {
        local,
        entry: {
          item_id: 'request:' + req.request_id, turn_id: req.turn_id || null, parent_item_id: null,
          kind: 'request', status: pending ? 'waiting' : 'completed',
          started_at: req.created_at || null, completed_at: pending ? null : req.resolved_at || null,
          request: req, tool: null, local,
        },
      };
      agentLooseRequestWrappers.set(req, held);
    }
    const at = agentTime(req.created_at);
    let index = out.length;
    if (at != null) {
      const later = times.findIndex((t) => t != null && t > at);
      if (later >= 0) index = later;
    }
    out.splice(index, 0, held.entry);
    times.splice(index, 0, at);
  }
  return out;
}

// How many files of a change a card shows, as many as crowd reads
// (AgentEventStore.requestFileLimit).
const AGENT_REQUEST_FILE_LIMIT = 256;

// The calls of every file a request covers (crow#1873). A change a harness
// makes to several files at once is one `file_change` call per file: the
// first keeps the change's id and the rest add `#1`, `#2`… (Codex,
// AgentRuntimeID.file), and a request names the first. crowd sends the rest
// beside the request's own call (`request_items`), and names the ones that
// didn't fit (`request_items_left_out`). `lookup(id)` finds a call the reader
// holds, and `leftOut` is what crowd said it didn't send (agentLeftOutOf):
// the open view's by default. `[item]` for any other call. The list's
// `missing` counts the files it doesn't hold: left out, past the first
// AGENT_REQUEST_FILE_LIMIT, or past what crowd reads of a change that large
// (`leftOut.fileCounts`). A card says its list is incomplete instead of
// showing fewer files as if they were all. With no `item`, `req` names the
// change's first call, which the reader doesn't hold (crowd left it out, a
// call too large for its frame): it counts as missing, and the change's
// other files are still listed (crow#1873 review).
function agentRequestFiles(item, lookup, leftOut, req) {
  const out = [];
  out.missing = 0;
  const first = item ? item.item_id : req && req.kind === 'file_change' ? agentStr(req.item_id) : '';
  if (!first) return out;
  if (item) {
    out.push(item);
    if (item.kind !== 'tool_call' || item.tool_kind !== 'file_change') return out;
  } else {
    out.missing++;
  }
  const turn = item ? item.turn_id : req.turn_id;
  const find = lookup || ((id) => (agentView && agentView.items.get(id)) || null);
  const absent = leftOut || (!lookup && agentView && agentView.requestItemsLeftOut) || null;
  // Each turn of the loop takes a call the reader holds or an id crowd named.
  for (let n = 1; ; n++) {
    const id = first + '#' + n;
    const f = find(id);
    if (!f && absent && absent.has(id)) { out.missing++; continue; }
    if (!f || f.kind !== 'tool_call' || f.tool_kind !== 'file_change' || f.turn_id !== turn) break;
    if (out.length < AGENT_REQUEST_FILE_LIMIT) out.push(f);
    else out.missing++;
  }
  const total = absent && absent.fileCounts ? Number(absent.fileCounts.get(first)) || 0 : 0;
  if (total > out.length + out.missing) out.missing = total - out.length;
  return out;
}

// What a snapshot says it didn't send (crow#1873): the ids of the calls it
// left out (`request_items_left_out`), and as `fileCounts` how many files a
// change has that is too large for crowd to read every file of
// (`request_file_counts`, by the change's first call).
function agentLeftOutOf(snap) {
  const out = new Set(Array.isArray(snap && snap.request_items_left_out) ? snap.request_items_left_out : []);
  const counts = snap && snap.request_file_counts && typeof snap.request_file_counts === 'object' ? snap.request_file_counts : {};
  out.fileCounts = new Map(Object.entries(counts).filter(([, n]) => Number.isInteger(n) && n > 0));
  return out;
}

// "2 more files of this change aren't shown", for a list missing some, or
// with none `shown`, "The change's file isn't shown".
function agentRequestMissingText(missing, shown) {
  if (shown === 0) return missing === 1 ? 'The change’s file isn’t shown.' : 'The change’s ' + missing + ' files aren’t shown.';
  return missing === 1 ? '1 more file of this change isn’t shown.' : missing + ' more files of this change aren’t shown.';
}

// One line of what a request asks to do. `harness` as for agentToolReader;
// `lookup` and `leftOut` as for agentRequestFiles.
function agentRequestSummary(req, item, harness, lookup, leftOut) {
  const input = item && item.input && typeof item.input === 'object' ? item.input : {};
  const name = (req && req.tool_name) || (item && item.tool_name) || '';
  let text = '';
  if (agentRequestIsClaude(harness)) {
    switch (name) {
      case 'Bash': text = input.command; break;
      case 'Edit': case 'MultiEdit': case 'Write': case 'Read': text = input.file_path; break;
      case 'NotebookEdit': text = input.notebook_path; break;
      case 'Grep': case 'Glob': text = input.pattern; break;
      case 'WebFetch': text = input.url; break;
      case 'WebSearch': text = input.query; break;
      case 'ExitPlanMode': text = 'The plan is ready'; break;
      default: text = name;
    }
  } else if (agentIsPlan(req, harness)) {
    text = 'The plan is ready';
  } else {
    switch (agentRequestKind(req, item, harness)) {
      case 'command': {
        // What the request asks about (crow#1873), not always its call's.
        const command = agentRequestCommand(req, item);
        text = agentRequestIsStdin(req) ? 'Input to ' + command : command;
        break;
      }
      case 'file_change': {
        // Every file the approval covers, relative to the worktree, and how
        // many it can't name.
        const files = agentRequestFiles(item, lookup, leftOut, req);
        const root = agentView && agentView.root;
        const total = files.length + files.missing;
        const names = files.map((f) => agentRelPath(agentRequestFilePath(f, harness), root));
        if (total > 1) {
          text = total + ' files' + (names.length
            ? ': ' + names.join(', ') + (files.missing ? ' and ' + files.missing + ' more' : '')
            : ', none shown');
        } else {
          text = item ? input.file_path || input.path : files.missing ? 'A file not shown' : '';
        }
        break;
      }
      case 'file_read': text = input.file_path || input.path; break;
      case 'mcp_elicitation': {
        // Which server asks, then what (crow#1873).
        const server = agentRequestServer(req, item);
        const reason = agentStr(req && req.reason);
        text = server && reason ? server + ': ' + reason : reason || server;
        break;
      }
      default:
        // A request about no call says what it asks in its reason (Codex's
        // permission request).
        text = item ? input.command || input.file_path || input.url || input.query || name
          : agentStr(req && req.reason) || name;
    }
  }
  text = String(text || name || '').replace(/\s+/g, ' ').trim();
  return text.length > 160 ? text.slice(0, 159) + '…' : text;
}

function agentRequestField(label, value, mono) {
  const row = el('div', 'agent-request-field');
  row.appendChild(el('span', 'agent-request-label', label));
  row.appendChild(el('span', 'agent-request-value' + (mono ? ' mono' : ''), String(value)));
  return row;
}

function agentRequestCode(label, text) {
  const frag = document.createDocumentFragment();
  if (label) frag.appendChild(el('div', 'agent-request-label', label));
  frag.appendChild(el('pre', 'agent-request-code', String(text == null ? '' : text)));
  return frag;
}

// A plan's text. It scrolls on its own, so a long one leaves the buttons in
// reach.
function agentRequestPlan(text) {
  const plan = el('div', 'agent-request-plan agent-md');
  plan.__planText = String(text || '');
  agentRenderMarkdown(plan, plan.__planText, false);
  return plan;
}

// The full request: the command and its description, the file and its
// proposed text, the URL, the plan, or the input as indented JSON. A
// session whose harness isn't Claude reads the request's kind and the
// contract's fields instead (agentRequestDetailsByKind). `harness` as for
// agentToolReader; `lookup` and `leftOut` as for agentRequestFiles.
function agentRequestDetails(req, item, harness, lookup, leftOut) {
  const body = el('div', 'agent-request-body');
  // Grok Build's plan is the request's reason: nothing else on it to show.
  if (agentIsPlan(req, harness) && !agentRequestIsClaude(harness)) {
    body.appendChild(agentRequestPlan(req.reason));
    return body;
  }
  const input = item && item.input && typeof item.input === 'object' ? item.input : {};
  const name = (req && req.tool_name) || (item && item.tool_name) || '';
  const has = (k) => input[k] != null && input[k] !== '';
  switch (agentRequestIsClaude(harness) ? name : null) {
    case 'Bash':
      body.appendChild(agentRequestCode(null, input.command || ''));
      if (has('description')) body.appendChild(el('div', 'agent-request-desc', input.description));
      break;
    case 'Edit':
      if (has('file_path')) body.appendChild(agentRequestField('File', input.file_path, true));
      body.appendChild(agentRequestCode(input.replace_all ? 'Replace every' : 'Replace', input.old_string || ''));
      body.appendChild(agentRequestCode('With', input.new_string || ''));
      break;
    case 'MultiEdit':
      if (has('file_path')) body.appendChild(agentRequestField('File', input.file_path, true));
      (Array.isArray(input.edits) ? input.edits : []).forEach((e, i) => {
        body.appendChild(agentRequestCode('Edit ' + (i + 1) + ': replace', (e && e.old_string) || ''));
        body.appendChild(agentRequestCode('With', (e && e.new_string) || ''));
      });
      break;
    case 'Write':
      if (has('file_path')) body.appendChild(agentRequestField('File', input.file_path, true));
      body.appendChild(agentRequestCode('Content', input.content || ''));
      break;
    case 'NotebookEdit':
      if (has('notebook_path')) body.appendChild(agentRequestField('Notebook', input.notebook_path, true));
      if (has('cell_id')) body.appendChild(agentRequestField('Cell', input.cell_id, true));
      body.appendChild(agentRequestCode(input.edit_mode === 'delete' ? 'Delete the cell' : 'New source', input.new_source || ''));
      break;
    case 'Read':
      if (has('file_path')) body.appendChild(agentRequestField('File', input.file_path, true));
      if (has('offset') || has('limit')) {
        body.appendChild(agentRequestField('Lines', (input.offset || 1) + (has('limit') ? ' (' + input.limit + ' lines)' : '')));
      }
      break;
    case 'Grep': case 'Glob':
      if (has('pattern')) body.appendChild(agentRequestField('Pattern', input.pattern, true));
      if (has('path')) body.appendChild(agentRequestField('In', input.path, true));
      if (has('glob')) body.appendChild(agentRequestField('Files', input.glob, true));
      break;
    case 'WebFetch':
      if (has('url')) body.appendChild(agentRequestField('URL', input.url, true));
      if (has('prompt')) body.appendChild(el('div', 'agent-request-desc', input.prompt));
      break;
    case 'WebSearch':
      if (has('query')) body.appendChild(agentRequestField('Search', input.query));
      break;
    case 'ExitPlanMode':
      body.appendChild(agentRequestPlan(input.plan));
      break;
    case null:
      agentRequestDetailsByKind(body, req, item, harness, lookup, leftOut);
      break;
    default:
      agentRequestJson(body, input);
  }
  if (item && item.input_truncated) body.appendChild(el('div', 'agent-call-note', 'The input was cut short.'));
  if (req && req.blocked_path) body.appendChild(agentRequestField('Outside the allowed folders', req.blocked_path, true));
  // The harness's reason, when it says more than the description already
  // does, less the lines that repeat the command and directory drawn above.
  const reason = agentReasonWithout(req && typeof req.reason === 'string' ? req.reason : '',
    [agentStr(req && req.command), agentStr(req && req.cwd)]);
  if (reason && reason !== String(input.description || '').trim() && reason !== agentRequestTitle(req, item, harness)) {
    body.appendChild(el('div', 'agent-request-reason', reason));
  }
  return body;
}

// `reason` less each `Label: value` line whose value is one of `values`: a
// harness that names what it asks about in its reason (Codex's `Command: …`
// and `Working directory: …`) and in the request's own fields says it twice.
// A line it doesn't match exactly stays, as does one whose label says more
// (`Command (the first 8000 of its 9000 characters): …`).
function agentReasonWithout(reason, values) {
  let out = String(reason || '').trim();
  for (const v of values) {
    if (!v) continue;
    for (let from = 0; ;) {
      const at = out.indexOf(': ' + v, from);
      if (at < 0) break;
      const start = out.lastIndexOf('\n', at) + 1;
      const end = at + 2 + v.length;
      const label = out.slice(start, at);
      if ((end === out.length || out[end] === '\n') && label && label.length <= 40 && !/[:(\n]/.test(label)) {
        out = (out.slice(0, start) + out.slice(end + 1)).trim();
        break;
      }
      from = at + 1;
    }
  }
  return out;
}

// The command a `command` request asks about: the request's own when it
// names one (crow#1873: a Codex subcommand's approval is about one command
// its running call starts, and a stdin approval about the running process it
// writes to), else its call's.
function agentRequestCommand(req, item) {
  const input = item && item.input && typeof item.input === 'object' ? item.input : {};
  return agentStr(req && req.command) || agentStr(input.command);
}

// A request to send input to a command already running (Codex's stdin
// approval), not to run one.
function agentRequestIsStdin(req) {
  return !!req && req.tool_name === 'write_stdin';
}

function agentRequestJson(body, input) {
  let json = '';
  try { json = JSON.stringify(input, null, 2); } catch (_) { json = ''; }
  if (json && json !== '{}') body.appendChild(agentRequestCode(null, json));
}

// A request from a harness that isn't Claude, by its kind: a command with
// its working directory, a file change with its diff (the call's result
// holds it before the change is made), every file of a change to several
// (crow#1873), a file read, an MCP server's request with what it asks (its
// message is the reason, below), else the call's input as JSON.
function agentRequestDetailsByKind(body, req, item, harness, lookup, leftOut) {
  const input = item && item.input && typeof item.input === 'object' ? item.input : {};
  const str = (v) => (typeof v === 'string' ? v : '');
  switch (agentRequestKind(req, item, harness)) {
    case 'command': {
      // The command the request asks about leads (crow#1873); its call's, when
      // that is another, says where it runs.
      const command = agentRequestCommand(req, item);
      const stdin = agentRequestIsStdin(req);
      if (stdin) body.appendChild(agentRequestField('Asks to', 'Send input to this running command'));
      body.appendChild(agentRequestCode(null, command));
      const cwd = str(req && req.cwd) || str(input.cwd);
      if (cwd) body.appendChild(agentRequestField('Directory', cwd, true));
      if (!stdin && str(input.command) && str(input.command) !== command) {
        body.appendChild(agentRequestField('Runs inside', input.command, true));
      }
      return;
    }
    case 'file_change': {
      const files = agentRequestFiles(item, lookup, leftOut, req);
      const total = files.length + files.missing;
      if (item && total < 2) {
        agentRequestFileChange(body, item, harness);
        return;
      }
      // One approval for them all: say so, then each file as its own, and
      // how many aren't shown, the request's own call among them when the
      // reader doesn't hold it.
      if (total > 1) body.appendChild(agentRequestField('Files', total + ', one approval for all of them'));
      for (const f of files) {
        const part = el('div', 'agent-request-file');
        agentRequestFileChange(part, f, harness);
        body.appendChild(part);
      }
      if (files.missing) {
        const note = el('div', 'agent-call-note agent-request-missing', agentRequestMissingText(files.missing, files.length));
        note.setAttribute('role', 'note');
        body.appendChild(note);
      }
      return;
    }
    case 'file_read':
      if (str(input.file_path) || str(input.path)) {
        body.appendChild(agentRequestField('File', str(input.file_path) || str(input.path), true));
      }
      return;
    case 'mcp_elicitation': {
      const server = agentRequestServer(req, item);
      if (server) body.appendChild(agentRequestField('Server', server, true));
      // An open form is filled in here; a settled one lists what was sent.
      if (agentRequestIsForm(req) && (req.status || 'pending') === 'pending' && agentRequestLive(req)) agentRequestForm(body, req);
      else agentRequestQuestionList(body, req);
      return;
    }
    default:
      agentRequestJson(body, input);
  }
}

// The path a file change's call writes, as its diff reads it.
function agentRequestFilePath(item, harness) {
  const diff = item && typeof agentFileDiff === 'function' ? agentFileDiff(item, harness) : null;
  const input = item && item.input && typeof item.input === 'object' ? item.input : {};
  return (diff && diff.path) || agentStr(input.file_path);
}

// One file of a change: where it is (and was, for a move), whether it is
// created or deleted, and its diff.
function agentRequestFileChange(body, item, harness) {
  const input = item && item.input && typeof item.input === 'object' ? item.input : {};
  const diff = item && typeof agentFileDiff === 'function' ? agentFileDiff(item, harness) : null;
  const path = agentRequestFilePath(item, harness);
  if (diff && diff.movedFrom) body.appendChild(agentRequestField('Move', diff.movedFrom, true));
  if (path) body.appendChild(agentRequestField(diff && diff.movedFrom ? 'To' : 'File', path, true));
  if (diff && diff.change === 'create') body.appendChild(agentRequestField('Change', 'Create the file'));
  else if (diff && diff.change === 'delete') body.appendChild(agentRequestField('Change', 'Delete the file'));
  if (diff && diff.hunks.length) body.appendChild(agentDiffNode(diff, null));
  else if (!diff || diff.unavailable) agentRequestJson(body, input);
}

// The MCP server a request is from: an MCP tool's server
// (`mcp__<server>__<tool>`), the server an elicitation that names no tool
// gives (`mcp__<server>`), else the name the request gives.
function agentRequestServer(req, item) {
  const name = (req && req.tool_name) || (item && item.tool_name) || '';
  const mcp = typeof agentMcpName === 'function' ? agentMcpName(name) : null;
  if (mcp) return mcp.server;
  const bare = /^mcp__([^_].*)$/.exec(name);
  return bare && !bare[1].includes('__') ? bare[1] : name;
}

// What an MCP server's request asks (its `questions`), each with its
// choices, or with what was sent once it is settled (`answers`).
function agentRequestQuestionList(body, req) {
  const questions = req && Array.isArray(req.questions) ? req.questions : [];
  const sent = req && req.answers && typeof req.answers === 'object' ? req.answers : null;
  for (const q of questions) {
    if (!q || typeof q !== 'object') continue;
    const options = (Array.isArray(q.options) ? q.options : [])
      .map((o) => (o && typeof o.label === 'string' ? o.label : '')).filter(Boolean);
    const label = agentStr(q.header) || agentStr(q.question) || 'Question';
    const answer = sent && Array.isArray(sent[q.id]) ? sent[q.id].join(', ') : '';
    // Once sent, a field with no answer went empty.
    const row = agentRequestField(label, sent ? answer || '—' : options.length ? options.join(', ') : agentStr(q.question));
    row.classList.add('agent-request-question');
    body.appendChild(row);
  }
}

// What the operator filled in, by request id: question id → the chosen
// labels, or the text typed. Kept across redraws; Approve sends it.
const agentFormDrafts = new Map();
// Each drawing's radio buttons get their own name: the same form can be
// open in the session and in the Inbox at once.
let agentFormSeq = 0;

// A new draft starts from each field's default (`default`, as answers read
// it), as the MCP spec has a client do: Approve sends what the server would
// have taken anyway, and the operator sees it.
function agentFormDraft(req) {
  let d = agentFormDrafts.get(req.request_id);
  if (!d) {
    // No prototype: a field named `constructor` is the form's (crow#1873 review).
    d = Object.create(null);
    for (const q of req.questions || []) {
      if (q && agentStr(q.id) && Array.isArray(q.default) && q.default.length) d[q.id] = q.default.map(String);
    }
    agentFormDrafts.set(req.request_id, d);
  }
  return d;
}

// The text box the operator was typing in: { request, question, input }. A
// redraw of its card (a new call, the Inbox's poll) puts the cursor back in
// the new box, where it was.
let agentFormFocus = null;

function agentFormTrackFocus(input, req, q) {
  input.addEventListener('focus', () => { agentFormFocus = { request: req.request_id, question: q.id, input }; });
  // Leaving the box forgets it; a redraw takes the box away instead, so it
  // is no longer in the page.
  input.addEventListener('blur', () => {
    queueMicrotask(() => { if (input.isConnected && agentFormFocus && agentFormFocus.input === input) agentFormFocus = null; });
  });
  const was = agentFormFocus;
  if (!was || was.request !== req.request_id || was.question !== q.id || was.input === input) return;
  queueMicrotask(() => {
    const active = document.activeElement;
    if (!input.isConnected || was.input.isConnected || agentFormFocus !== was) return;
    if (active && active !== document.body) return;
    input.focus();
    try { input.setSelectionRange(was.input.selectionStart, was.input.selectionEnd); } catch (_) { /* no selection */ }
  });
}

// Whether a field holds its default as it started (a multi-select's picks
// in any order).
function agentFormHoldsDefault(q, held) {
  if (!Array.isArray(q.default) || !q.default.length || !Array.isArray(held) || held.length !== q.default.length) return false;
  const want = q.default.map(String);
  const have = held.map(String);
  if (q.multi_select) { want.sort(); have.sort(); }
  return want.every((v, i) => v === have[i]);
}

// The form's answers for `approve`: what each field holds. A field that
// still holds its default is left out, so the runner sends the server's
// default as the server gave it: an answer is trimmed, and "" or "  - "
// would not survive as one (crow#1873 review). A field that started with
// its default and was emptied goes as `[]`, so it is sent empty, not with
// that default; one with no default left empty is left out, for a default
// the reason names or none.
function agentFormAnswers(req) {
  const d = agentFormDraft(req);
  const out = {};
  for (const q of (req && req.questions) || []) {
    if (!q || !agentStr(q.id)) continue;
    if (agentFormHoldsDefault(q, d[q.id])) continue;
    const picked = (d[q.id] || []).map((v) => String(v).trim()).filter(Boolean);
    if (picked.length) out[q.id] = picked;
    else if (Array.isArray(q.default) && q.default.length) out[q.id] = [];
  }
  return out;
}

// What a sent form's fields held, for its card to list until the runner's
// record arrives: the answers sent, and the default of each field left out
// because it held it.
function agentFormSent(req, answers) {
  const out = Object.assign(Object.create(null), answers || {});
  for (const q of (req && req.questions) || []) {
    if (!q || !agentStr(q.id) || out[q.id] !== undefined) continue;
    if (Array.isArray(q.default) && q.default.length) out[q.id] = q.default.map(String);
  }
  return Object.keys(out).length ? out : null;
}

// An MCP server's form (crow#1873): a field per question, its choices as
// radio buttons (check boxes when it takes several), else a text box, each
// filled in with its default to start, and marked Required when the form
// needs it. What the fields show is what Approve sends (agentFormAnswers).
function agentRequestForm(body, req) {
  const draft = agentFormDraft(req);
  const form = el('div', 'agent-request-form');
  form.dataset.request = req.request_id;
  const seq = ++agentFormSeq;
  req.questions.forEach((q, qi) => {
    if (!q || typeof q !== 'object' || !agentStr(q.id)) return;
    const field = el('fieldset', 'agent-request-form-field');
    field.dataset.question = q.id;
    const title = agentStr(q.header) || agentStr(q.question) || q.id;
    const legend = el('legend', 'agent-request-label', title);
    // A field the form can't be sent without says so here.
    if (q.required === true) legend.appendChild(el('span', 'agent-request-form-required', 'Required'));
    field.appendChild(legend);
    if (agentStr(q.header) && agentStr(q.question) && q.question !== q.header) {
      field.appendChild(el('div', 'agent-request-desc', q.question));
    }
    const options = (Array.isArray(q.options) ? q.options : []).filter((o) => o && agentStr(o.label));
    const picked = draft[q.id] || [];
    if (!options.length) {
      // A list of free text takes one value a line, its whole default shown
      // (crow#1873 review); a default with a line break gets a box that
      // keeps line breaks.
      const list = q.multi_select === true;
      const lines = list ? Math.max(picked.length, 2)
        : Array.isArray(q.default) ? String(q.default[0] || '').split('\n').length : 1;
      const multi = list || lines > 1;
      const input = el(multi ? 'textarea' : 'input', 'agent-request-form-input');
      if (multi) input.rows = Math.min(lines, 6);
      else input.type = 'text';
      input.value = list ? picked.join('\n') : picked[0] || '';
      if (list) input.placeholder = 'One per line';
      input.setAttribute('aria-label', title);
      // As typed: a box put back to its default holds it again.
      input.addEventListener('input', () => { draft[q.id] = list ? input.value.split('\n') : [input.value]; });
      agentFormTrackFocus(input, req, q);
      field.appendChild(input);
    } else {
      const name = 'agent-form-' + seq + '-' + qi;
      // A picked radio button can't be unpicked: Clear empties the field,
      // which is then sent empty. A field the form needs has none.
      const clear = q.multi_select || q.required === true ? null : el('button', 'agent-request-form-clear', 'Clear');
      for (const o of options) {
        const choice = el('label', 'agent-request-form-choice');
        const input = el('input');
        input.type = q.multi_select ? 'checkbox' : 'radio';
        input.name = name;
        input.value = o.label;
        input.checked = picked.includes(o.label);
        input.addEventListener('change', () => {
          const now = draft[q.id] || [];
          if (!q.multi_select) draft[q.id] = input.checked ? [o.label] : [];
          else draft[q.id] = input.checked ? now.filter((l) => l !== o.label).concat([o.label]) : now.filter((l) => l !== o.label);
          if (clear) clear.hidden = !draft[q.id].length;
        });
        choice.appendChild(input);
        choice.appendChild(el('span', 'agent-request-form-label', o.label));
        if (agentStr(o.description)) choice.appendChild(el('span', 'agent-request-desc', o.description));
        field.appendChild(choice);
      }
      if (clear) {
        clear.type = 'button';
        clear.hidden = !picked.length;
        clear.setAttribute('aria-label', 'Clear ' + title);
        clear.addEventListener('click', (e) => {
          e.preventDefault();
          draft[q.id] = [];
          field.querySelectorAll('input').forEach((i) => { i.checked = false; });
          clear.hidden = true;
        });
        field.appendChild(clear);
      }
    }
    form.appendChild(field);
  });
  body.appendChild(form);
}

// ---------------------------------------------------------------------------
// Buttons
// ---------------------------------------------------------------------------

// `respond(requestId, decision, feedback, answers)` sends the click: the open
// session's `respondToAgentRequest`, or the Inbox's own (inbox.js,
// crow#1714). `answers` fill in a form.
function agentDecisionButton(req, decision, label, className, respond) {
  const b = el('button', 'agent-request-btn ' + className, label);
  b.type = 'button';
  b.dataset.requestId = req.request_id;
  b.dataset.decision = decision;
  b.onclick = (e) => {
    e.preventDefault();
    agentCloseRequestMenus();
    // Accepting a form sends what was filled in (crow#1873).
    const answers = decision === 'accept' && agentRequestIsForm(req) ? agentFormAnswers(req) : undefined;
    (respond || respondToAgentRequest)(req.request_id, decision, undefined, answers);
  };
  return b;
}

// Decline and Approve, Approve filled, and a "…" menu with the rest. A plan
// gets Keep planning and Approve. `respond` as for agentDecisionButton;
// `harness` as for agentToolReader.
function agentApprovalActions(req, respond, harness) {
  const actions = el('div', 'agent-request-actions');
  const offered = agentOfferedDecisions(req);
  if (agentIsPlan(req, harness)) {
    actions.appendChild(agentDecisionButton(req, 'decline', 'Keep planning', 'secondary', respond));
    actions.appendChild(agentDecisionButton(req, 'accept', 'Approve', 'primary', respond));
    return actions;
  }
  const more = [];
  if (offered.includes('accept_for_session')) more.push(['accept_for_session', 'Always allow this session']);
  if (offered.includes('cancel')) more.push(['cancel', 'Cancel']);
  if (more.length) {
    const wrap = el('div', 'agent-request-more');
    const toggle = el('button', 'agent-request-btn agent-request-more-btn', '…');
    toggle.type = 'button';
    toggle.dataset.requestId = req.request_id;
    toggle.dataset.decision = 'menu';
    toggle.setAttribute('aria-label', 'More approval options');
    toggle.setAttribute('aria-haspopup', 'menu');
    toggle.setAttribute('aria-expanded', 'false');
    const menu = el('div', 'agent-request-menu');
    menu.setAttribute('role', 'menu');
    menu.hidden = true;
    for (const [decision, label] of more) {
      const item = agentDecisionButton(req, decision, label, 'menu-item', respond);
      item.setAttribute('role', 'menuitem');
      menu.appendChild(item);
    }
    toggle.onclick = (e) => {
      e.preventDefault();
      e.stopPropagation();
      const open = menu.hidden;
      agentCloseRequestMenus();
      menu.hidden = !open;
      toggle.setAttribute('aria-expanded', String(open));
    };
    wrap.appendChild(toggle);
    wrap.appendChild(menu);
    actions.appendChild(wrap);
  }
  if (offered.includes('decline')) actions.appendChild(agentDecisionButton(req, 'decline', 'Decline', 'secondary', respond));
  if (offered.includes('accept')) actions.appendChild(agentDecisionButton(req, 'accept', 'Approve', 'primary', respond));
  return actions;
}

// The "…" menus of the open session and of the Inbox board.
const AGENT_REQUEST_MENUS = '#agent-view .agent-request-menu, #board .agent-request-menu';

function agentCloseRequestMenus(except) {
  document.querySelectorAll(AGENT_REQUEST_MENUS).forEach((m) => {
    if (m === except || m.hidden) return;
    m.hidden = true;
    const toggle = m.parentNode && m.parentNode.querySelector('.agent-request-more-btn');
    if (toggle) toggle.setAttribute('aria-expanded', 'false');
  });
}

// What the row says under its title: waiting, sending, or why it can't be
// answered.
function agentRequestStateText(req) {
  if (!agentRequestLive(req)) return 'The agent process is gone. Stop or restart the run to respond.';
  if (agentResponding.has(req.request_id)) return 'Sending…';
  return 'Waiting for approval';
}

// Buttons follow the request's state without redrawing their row: disabled
// while an answer is in flight or when the request isn't live.
function agentSyncRequestControls(view) {
  const root = document.getElementById('agent-view');
  if (!root) return;
  root.querySelectorAll('[data-request-id]').forEach((node) => {
    const id = node.dataset.requestId;
    const req = view && view.requests.get(id);
    const answerable = !!req && req.status === 'pending' && agentRequestLive(req) && !agentResponding.has(id);
    if (node.tagName === 'BUTTON') node.disabled = !answerable;
  });
  root.querySelectorAll('.agent-request[data-request]').forEach((card) => {
    const id = card.dataset.request;
    const req = view && view.requests.get(id);
    if (!req) return;
    const state = card.querySelector('.agent-request-state');
    if (state) state.textContent = agentRequestStateText(req);
    card.classList.toggle('responding', agentResponding.has(id));
    const err = card.querySelector('.agent-request-error');
    if (err) {
      const msg = agentRequestErrors.get(id) || '';
      err.textContent = msg;
      err.hidden = !msg;
    }
  });
  // A plan drawn as plain text before markdown-it loaded draws again (a
  // no-op once it has).
  root.querySelectorAll('.agent-request-plan').forEach((plan) => {
    if (typeof plan.__planText === 'string') agentRenderMarkdown(plan, plan.__planText, false);
  });
}

// ---------------------------------------------------------------------------
// The `request` row
// ---------------------------------------------------------------------------

// "from {subagent title}" for a request a subagent raised (crow#1629), else
// null.
function agentRequestFrom(req) {
  return typeof agentRequestFromLine === 'function' ? agentRequestFromLine(req) : null;
}

function agentApprovalCard(req, item, inBar) {
  const card = el('div', 'agent-request agent-approval' + (agentIsPlan(req) ? ' agent-plan' : '')
    + (agentRequestLive(req) ? '' : ' not-live') + (inBar ? ' in-bar' : ''));
  card.dataset.request = req.request_id;
  card.setAttribute('role', 'group');
  card.setAttribute('aria-label', agentRequestTitle(req, item));
  const head = el('div', 'agent-request-head');
  head.appendChild(el('span', 'agent-request-title', agentRequestTitle(req, item)));
  const state = el('span', 'agent-request-state', agentRequestStateText(req));
  head.appendChild(state);
  card.appendChild(head);
  card.appendChild(agentRequestDetails(req, item));
  const err = el('div', 'agent-request-error');
  err.setAttribute('role', 'alert');
  err.hidden = true;
  card.appendChild(err);
  card.appendChild(agentApprovalActions(req));
  return card;
}

// A settled request, or a question (answered in the panel): its title, its
// outcome, and the call it was about when opened.
function agentRequestDoneRow(row, ctx, outcome) {
  const req = row.item.request;
  const tool = row.item.tool;
  const d = agentDetails('agent-row agent-request-done', ctx);
  d.dataset.itemId = row.item.item_id;
  const sum = el('summary', 'agent-row-summary');
  sum.appendChild(el('span', 'agent-row-label', agentRequestTitle(req, tool)));
  const summary = agentIsQuestion(req) ? '' : agentRequestSummary(req, tool);
  if (summary) sum.appendChild(el('span', 'agent-row-preview', summary));
  if (outcome) {
    const kind = outcome === 'Approved' || outcome === 'Always allowed' || outcome === 'Answered' ? 'ok'
      : outcome === 'Waiting' ? 'waiting' : 'declined';
    sum.appendChild(el('span', 'agent-chip agent-chip-outcome agent-chip-' + kind, outcome));
  }
  d.appendChild(sum);
  const body = el('div', 'agent-row-body');
  if (agentIsQuestion(req)) {
    const answers = req.answers || {};
    for (const q of req.questions || []) {
      const a = answers[q.id];
      body.appendChild(agentRequestField(String(q.header || '').trim() || q.question,
        Array.isArray(a) && a.length ? a.join(', ') : '—'));
    }
  } else {
    body.appendChild(agentRequestDetails(req, tool));
    if (req.feedback) body.appendChild(agentRequestField('Feedback', req.feedback));
  }
  d.appendChild(body);
  return d;
}

// A request's row redraws when its call, or another file its approval
// covers (crow#1873), changes.
agentRowSigs.request = (row) => {
  const files = agentRequestFiles(row.item.tool || null, undefined, undefined, row.item.request);
  return [agentStamp(row.item), !!row.live, !!row.streaming, files.map(agentStamp).join(','), files.missing || 0].join('|');
};

agentRowRenderers.request = (row, ctx) => {
  const req = row.item.request;
  if (req.status === 'pending' && !agentIsQuestion(req)) return agentApprovalCard(req, row.item.tool, false);
  if (req.status === 'pending') {
    const local = row.item.local;
    const outcome = local === 'sent' ? 'Answered by message' : local === 'dismissed' ? 'Dismissed' : 'Waiting';
    return agentRequestDoneRow(row, ctx, outcome);
  }
  return agentRequestDoneRow(row, ctx, agentRequestOutcome(req));
};

// ---------------------------------------------------------------------------
// The bar and the question panel above the composer
// ---------------------------------------------------------------------------

// Creates them between the status lines and the composer, once.
function ensureAgentRequestDom() {
  const root = document.getElementById('agent-view');
  const form = document.getElementById('agent-composer');
  if (!root || !form) return null;
  let bar = document.getElementById('agent-request-bar');
  if (!bar) {
    bar = el('div', 'agent-request-bar');
    bar.id = 'agent-request-bar';
    bar.hidden = true;
    root.insertBefore(bar, form);
  }
  let panel = document.getElementById('agent-question');
  if (!panel) {
    panel = el('div', 'agent-question');
    panel.id = 'agent-question';
    panel.setAttribute('role', 'group');
    panel.hidden = true;
    root.insertBefore(panel, form);
  }
  let prev = document.getElementById('agent-prev');
  if (!prev) {
    prev = el('button', 'agent-prev', 'Previous');
    prev.id = 'agent-prev';
    prev.type = 'button';
    prev.hidden = true;
    prev.onclick = (e) => { e.preventDefault(); agentQuestionStep(-1); };
    const send = document.getElementById('agent-send');
    send.parentNode.insertBefore(prev, send);
  }
  return { bar, panel, prev };
}

// After each render: the bar, the panel, the composer's mode and the
// buttons' state.
function renderAgentRequests(view) {
  const dom = ensureAgentRequestDom();
  if (!dom || !view || agentView !== view) return;
  renderAgentRequestBar(view, dom.bar);
  renderAgentQuestionPanel(view, dom.panel);
  renderAgentComposerMode();
  agentSyncRequestControls(view);
}

function renderAgentRequestBar(view, bar) {
  const approvals = agentPendingApprovals(view);
  const req = approvals[0] || null;
  const from = req ? agentRequestFrom(req) : null;
  const files = req ? agentRequestFiles(view.items.get(req.item_id) || null, undefined, undefined, req) : [];
  const sig = req ? [req.request_id, JSON.stringify(req.response_capability), approvals.length,
    files.map(agentStamp).join(','), files.missing || 0, from].join('|') : '';
  if (bar.__sig === sig) return;
  bar.__sig = sig;
  bar.textContent = '';
  bar.hidden = !req;
  if (!req) return;
  const item = view.items.get(req.item_id) || null;
  const card = el('div', 'agent-request agent-request-compact' + (agentRequestLive(req) ? '' : ' not-live'));
  card.dataset.request = req.request_id;
  const head = el('div', 'agent-request-head');
  head.appendChild(el('span', 'agent-request-title', agentRequestTitle(req, item)));
  if (approvals.length > 1) head.appendChild(el('span', 'agent-request-count', '1 of ' + approvals.length));
  if (from) head.appendChild(el('span', 'agent-request-from', from));
  const summary = agentRequestSummary(req, item);
  if (summary) head.appendChild(el('span', 'agent-request-summary', summary));
  card.appendChild(head);
  if (!agentRequestLive(req)) card.appendChild(el('div', 'agent-request-state', agentRequestStateText(req)));
  const err = el('div', 'agent-request-error');
  err.setAttribute('role', 'alert');
  err.hidden = true;
  card.appendChild(err);
  card.appendChild(agentApprovalActions(req));
  bar.appendChild(card);
}

function renderAgentQuestionPanel(view, panel) {
  const state = agentComposerState(view);
  // A subagent's thread has no composer to answer in (crow#1629): the panel
  // waits in the main thread, and is hidden, so its keys stay off too.
  const req = state.mode === 'question' && !view.thread ? state.request : null;
  if (!req) {
    if (!panel.hidden || panel.__sig) { panel.hidden = true; panel.textContent = ''; panel.__sig = ''; }
    return;
  }
  const draft = agentQuestionDraft(req);
  const q = req.questions[draft.index];
  const picks = draft.picks[q.id] || [];
  const responding = agentResponding.has(req.request_id);
  const error = agentRequestErrors.get(req.request_id) || '';
  const from = agentRequestFrom(req);
  const sig = JSON.stringify([req.request_id, req.response_capability, draft.index, picks, responding, error, from]);
  if (panel.__sig === sig) return;
  panel.__sig = sig;
  panel.hidden = false;
  panel.textContent = '';
  panel.dataset.request = req.request_id;
  panel.setAttribute('aria-label', q.question);
  const head = el('div', 'agent-question-head');
  head.appendChild(el('span', 'agent-question-progress', (draft.index + 1) + '/' + req.questions.length));
  if (q.header) head.appendChild(el('span', 'agent-question-header', q.header));
  if (from) head.appendChild(el('span', 'agent-request-from', from));
  if (!agentRequestLive(req)) {
    const dismiss = el('button', 'agent-question-dismiss', 'Dismiss');
    dismiss.type = 'button';
    dismiss.onclick = (e) => { e.preventDefault(); dismissAgentQuestion(req.request_id, 'dismissed'); };
    head.appendChild(dismiss);
  }
  panel.appendChild(head);
  panel.appendChild(el('div', 'agent-question-text', q.question));
  if (!agentRequestLive(req)) {
    panel.appendChild(el('div', 'agent-question-note',
      'The agent restarted while it waited: your answer goes to it as a message.'));
  }
  const list = el('div', 'agent-question-options');
  list.setAttribute('role', q.multi_select ? 'group' : 'radiogroup');
  (q.options || []).forEach((o, i) => {
    const on = picks.includes(o.label);
    const b = el('button', 'agent-question-option' + (on ? ' selected' : ''));
    b.type = 'button';
    b.setAttribute('role', q.multi_select ? 'checkbox' : 'radio');
    b.setAttribute('aria-checked', String(on));
    b.disabled = responding;
    if (i < 9) b.appendChild(el('span', 'agent-question-key', String(i + 1)));
    const text = el('span', 'agent-question-option-text');
    text.appendChild(el('span', 'agent-question-option-label', o.label));
    if (o.description) text.appendChild(el('span', 'agent-question-option-desc', o.description));
    b.appendChild(text);
    b.onclick = (e) => { e.preventDefault(); agentPickOption(req.request_id, q.id, o.label); };
    list.appendChild(b);
  });
  panel.appendChild(list);
  if (q.multi_select) panel.appendChild(el('div', 'agent-question-note', 'Pick any that apply.'));
  const err = el('div', 'agent-request-error', error);
  err.setAttribute('role', 'alert');
  err.hidden = !error;
  panel.appendChild(err);
}

// ---------------------------------------------------------------------------
// The composer: its mode, its placeholder and its send button
// ---------------------------------------------------------------------------

const AGENT_PLACEHOLDER = 'Message the agent…';

// Puts the composer in the state's mode. The textarea is shared: in a
// question it holds that question's typed answer, and the message draft
// comes back when the question closes.
function renderAgentComposerMode() {
  const view = agentView;
  const input = document.getElementById('agent-input');
  const send = document.getElementById('agent-send');
  const prev = document.getElementById('agent-prev');
  if (!input || !send) return;
  const state = agentComposerState(view);
  const was = view ? view.composerMode || 'message' : 'message';
  const wasQuestion = view ? view.composerQuestion || null : null;
  const req = state.request || null;
  const nowQuestion = state.mode === 'question' ? req.request_id : null;
  if (view && (was !== state.mode || wasQuestion !== nowQuestion)) {
    dictationMark(agentComposerFor(view.sessionId));
    // Leaving a question: keep what was typed with it, bring the draft back.
    if (was === 'question' && wasQuestion) agentStashTyped(view, wasQuestion, input.value);
    if (state.mode === 'question') {
      if (was !== 'question') agentDrafts.set(view.sessionId, input.value);
      agentLoadTyped(req, input);
    } else if (was === 'question') {
      input.value = agentDrafts.get(view.sessionId) || '';
      if (typeof agentAutosize === 'function') agentAutosize(input);
    }
    view.composerMode = state.mode;
    view.composerQuestion = nowQuestion;
  }
  let placeholder = AGENT_PLACEHOLDER;
  let label = '';
  let showPrev = false;
  let blocked = false;
  if (state.mode === 'approval') {
    placeholder = 'Send feedback to decline this request';
    blocked = agentResponding.has(req.request_id);
  } else if (state.mode === 'question') {
    const draft = agentQuestionDraft(req);
    const q = req.questions[draft.index];
    placeholder = (q.options || []).length
      ? 'Type your own answer, or leave this blank to use the selected option'
      : 'Type your answer';
    const last = draft.index === req.questions.length - 1;
    label = !last ? 'Next' : req.questions.length === 1 ? 'Submit answer' : 'Submit answers';
    showPrev = draft.index > 0;
    blocked = agentResponding.has(req.request_id);
  }
  input.placeholder = placeholder;
  input.setAttribute('aria-label', state.mode === 'message' ? 'Message the agent' : placeholder);
  // A question's button is in words. A message's is agent-composer.js's.
  if (label) composerFace(send, null, label);
  else if (state.mode === 'approval') composerFace(send, 'send', 'Send feedback', placeholder);
  send.disabled = !view || !!view.sending || blocked;
  if (prev) { prev.hidden = !showPrev; prev.disabled = blocked; }
  // Stop, steer or queue and the rest (agent-composer.js, crow#1631). In a
  // request's mode it leaves the send button as set here.
  if (typeof agentComposerRender === 'function') agentComposerRender();
}

function agentStashTyped(view, requestId, text) {
  const req = view.requests.get(requestId);
  const draft = agentQuestionDrafts.get(requestId);
  if (!req || !draft || !Array.isArray(req.questions)) return;
  const q = req.questions[draft.index];
  if (q) draft.typed[q.id] = text;
}

function agentLoadTyped(req, input) {
  const draft = agentQuestionDraft(req);
  const q = req.questions[draft.index];
  input.value = (q && draft.typed[q.id]) || '';
  if (typeof agentAutosize === 'function') agentAutosize(input);
}

// What the box holds in a question, as dictation.js takes it: the open
// question's typed answer. Null when it holds the message. It still writes to
// that answer once the box has moved on or the session is closed.
function agentQuestionSlot(view) {
  const req = view && view.composerMode === 'question' && view.requests.get(view.composerQuestion);
  if (!req) return null;
  const typed = agentQuestionDraft(req).typed;
  const q = req.questions[agentQuestionDraft(req).index];
  if (!q) return null;
  return {
    key: req.request_id + '/' + q.id,
    get text() { return typed[q.id] || ''; },
    set text(text) {
      typed[q.id] = text;
      inboxShowTyped(req.request_id, q.id, text);
    },
  };
}

// The composer's input event. In a question it is that question's answer,
// not the message draft: returns true so agent-view.js leaves the draft be.
function agentRequestsTakeInput(view, input) {
  if (!view || view.composerMode !== 'question' || !view.composerQuestion) return false;
  const req = view.requests.get(view.composerQuestion);
  if (!req) return false;
  const draft = agentQuestionDraft(req);
  const q = req.questions[draft.index];
  if (q) draft.typed[q.id] = input.value;
  renderAgentComposerMode();
  return true;
}

// The session's view is closing: keep a question's typed answer with it and
// put the message draft back, so agent-view.js saves the draft.
function agentRequestsClosed(view) {
  clearTimeout(agentAdvanceTimer);
  agentAdvanceTimer = null;
  const input = document.getElementById('agent-input');
  if (view && input && view.composerMode === 'question' && view.composerQuestion) {
    agentStashTyped(view, view.composerQuestion, input.value);
    input.value = agentDrafts.get(view.sessionId) || '';
  }
  if (view) { view.composerMode = 'message'; view.composerQuestion = null; }
  for (const id of ['agent-request-bar', 'agent-question']) {
    const node = document.getElementById(id);
    if (node) { node.hidden = true; node.textContent = ''; node.__sig = ''; }
  }
  const prev = document.getElementById('agent-prev');
  if (prev) prev.hidden = true;
  if (input) { input.placeholder = AGENT_PLACEHOLDER; input.setAttribute('aria-label', 'Message the agent'); }
}

// Attachments the composer would send: `agentComposerAttachments()`, from
// agent-composer.js (crow#1631).
function agentPendingAttachments(view) {
  if (typeof agentComposerAttachments !== 'function') return [];
  const list = agentComposerAttachments(view);
  return Array.isArray(list) ? list : [];
}

// The composer's send, when a request takes it: a promise of whether it
// went, or null to send an ordinary message.
function agentComposerRoute(view, input) {
  const state = agentComposerState(view);
  if (state.mode === 'approval') return agentSendApprovalFeedback(view, state.request, input);
  if (state.mode === 'question') return agentQuestionStep(1);
  return null;
}

async function agentSendApprovalFeedback(view, req, input) {
  const text = input.value;
  if (!text.trim()) return false;
  if (agentPendingAttachments(view).length) {
    view.sendError = 'Send approval feedback without attachments.';
    renderAgentSendState();
    return false;
  }
  view.sendError = null;
  const ok = await respondToAgentRequest(req.request_id, 'decline', text.trim());
  if (ok) {
    if (agentDrafts.get(view.sessionId) === text) agentDrafts.delete(view.sessionId);
    if (agentView === view && input.value === text) {
      input.value = '';
      if (typeof agentAutosize === 'function') agentAutosize(input);
      agentDrafts.delete(view.sessionId);
    }
  }
  if (agentView === view) renderAgentSendState();
  return ok;
}

// ---------------------------------------------------------------------------
// Answering
// ---------------------------------------------------------------------------

function agentRequestRender(view) {
  if (agentView !== view) return;
  if (typeof scheduleAgentRender === 'function') scheduleAgentRender();
  agentSyncRequestControls(view);
  renderAgentComposerMode();
}

// The request settled here before its event came back: show the outcome
// now. The event, when it arrives, replaces it.
function agentSettleLocally(view, req, patch) {
  if (!view.requests.has(req.request_id)) return;
  view.requests.delete(req.request_id);
  view.resolved.set(req.request_id, Object.assign({}, req, {
    status: 'resolved', resolved_at: new Date().toISOString(),
  }, patch));
}

// One click: a fresh command id through `approve`. Ignored while an answer
// to this request is in flight or when it isn't live.
async function respondToAgentRequest(requestId, decision, feedback, answers) {
  const view = agentView;
  if (!view) return false;
  const req = view.requests.get(requestId);
  if (!req || req.status !== 'pending' || !agentRequestLive(req) || agentResponding.has(requestId)) return false;
  if (decision !== 'decline' && decision !== 'accept'
    && !agentOfferedDecisions(req).includes(decision)) return false;
  const commandId = agentNewCommandId();
  agentResponding.set(requestId, { commandId, decision });
  agentRequestErrors.delete(requestId);
  agentRequestRender(view);
  const params = { session_id: view.sessionId, request_id: requestId, decision, command_id: commandId };
  if (feedback) params.feedback = feedback;
  const filled = answers && Object.keys(answers).length ? answers : null;
  if (filled) params.answers = filled;
  let ok = false;
  try {
    await rpc('approve', params);
    ok = true;
  } catch (e) {
    agentRequestErrors.set(requestId, 'Couldn’t send: ' + ((e && e.message) || String(e)));
  } finally {
    agentResponding.delete(requestId);
  }
  if (ok) {
    // A form's card lists every field's answer, its default when it held it.
    const sent = decision === 'accept' && agentRequestIsForm(req) ? agentFormSent(req, filled) : filled;
    agentSettleLocally(view, req, { decision, feedback: feedback || undefined, answers: sent || undefined });
    agentFormDrafts.delete(requestId);
  }
  agentRequestRender(view);
  return ok;
}

// A pick in the open question. A single-select pick shows, then moves on.
function agentPickOption(requestId, questionId, label) {
  const view = agentView;
  if (!view) return;
  const req = view.requests.get(requestId);
  if (!req || agentResponding.has(requestId) || !Array.isArray(req.questions)) return;
  const draft = agentQuestionDraft(req);
  const q = req.questions[draft.index];
  if (!q || q.id !== questionId) return;
  const picks = draft.picks[q.id] || [];
  if (q.multi_select) {
    draft.picks[q.id] = picks.includes(label) ? picks.filter((l) => l !== label) : picks.concat([label]);
  } else {
    draft.picks[q.id] = [label];
    // The pick is the answer: drop what was typed for it.
    draft.typed[q.id] = '';
    const input = document.getElementById('agent-input');
    if (input && view.composerQuestion === requestId) { input.value = ''; agentAutosize(input); }
  }
  agentRequestErrors.delete(requestId);
  renderAgentRequests(view);
  if (!q.multi_select && draft.index < req.questions.length - 1) {
    clearTimeout(agentAdvanceTimer);
    const index = draft.index;
    agentAdvanceTimer = setTimeout(() => {
      agentAdvanceTimer = null;
      if (agentView !== view || draft.index !== index || !view.requests.has(requestId)) return;
      agentQuestionStep(1);
    }, AGENT_ADVANCE_MS);
  }
}

// The send button (or Enter) in a question: the next question, or submit on
// the last; `-1` goes back. Returns a promise of whether it submitted.
async function agentQuestionStep(delta) {
  const view = agentView;
  const input = document.getElementById('agent-input');
  const state = agentComposerState(view);
  if (state.mode !== 'question' || !input) return false;
  const req = state.request;
  if (agentResponding.has(req.request_id)) return false;
  clearTimeout(agentAdvanceTimer);
  agentAdvanceTimer = null;
  const draft = agentQuestionDraft(req);
  const q = req.questions[draft.index];
  draft.typed[q.id] = input.value;
  dictationMark(agentComposerFor(view.sessionId));
  if (delta < 0) {
    if (draft.index === 0) return false;
    draft.index -= 1;
  } else if (!agentQuestionAnswered(q, draft)) {
    agentRequestErrors.set(req.request_id, 'Pick an option or type an answer.');
    renderAgentRequests(view);
    return false;
  } else if (draft.index < req.questions.length - 1) {
    draft.index += 1;
  } else {
    return submitAgentQuestion(view, req);
  }
  agentRequestErrors.delete(req.request_id);
  agentLoadTyped(req, input);
  renderAgentRequests(view);
  return false;
}

async function submitAgentQuestion(view, req) {
  const draft = agentQuestionDraft(req);
  const missing = req.questions.findIndex((q) => !agentQuestionAnswered(q, draft));
  if (missing >= 0) {
    draft.index = missing;
    agentRequestErrors.set(req.request_id, 'Answer question ' + (missing + 1) + ' first.');
    const input = document.getElementById('agent-input');
    if (input) agentLoadTyped(req, input);
    renderAgentRequests(view);
    return false;
  }
  const live = agentRequestLive(req);
  const commandId = agentNewCommandId();
  agentResponding.set(req.request_id, { commandId, decision: 'accept' });
  agentRequestErrors.delete(req.request_id);
  renderAgentRequests(view);
  let ok = false;
  try {
    if (live) {
      await rpc('answer-question', {
        session_id: view.sessionId, request_id: req.request_id,
        answers: agentQuestionAnswers(req, draft), command_id: commandId,
      });
    } else {
      // Its runner is gone: the answers go as an ordinary message.
      await rpc('send', { session_id: view.sessionId, text: agentQuestionMessage(req, draft), raw: true });
    }
    ok = true;
  } catch (e) {
    agentRequestErrors.set(req.request_id, 'Couldn’t send: ' + ((e && e.message) || String(e)));
  } finally {
    agentResponding.delete(req.request_id);
  }
  if (ok) {
    if (live) {
      const answers = {};
      for (const q of req.questions) answers[q.id] = agentQuestionLabels(q, draft);
      agentSettleLocally(view, req, { decision: 'accept', answers });
    } else {
      agentDismissedFor(view.sessionId).set(req.request_id, 'sent');
    }
    agentQuestionDrafts.delete(req.request_id);
    if (agentView === view) {
      // The typed answer went with it; the message draft comes back.
      view.composerMode = 'message';
      view.composerQuestion = null;
      const input = document.getElementById('agent-input');
      if (input) { input.value = agentDrafts.get(view.sessionId) || ''; agentAutosize(input); }
      view.stuck = true;
    }
  }
  agentRequestRender(view);
  return ok;
}

// Put away a question answered elsewhere, or one the operator won't answer.
function dismissAgentQuestion(requestId, how) {
  const view = agentView;
  if (!view) return;
  agentDismissedFor(view.sessionId).set(requestId, how || 'dismissed');
  agentRequestRender(view);
}

// ---------------------------------------------------------------------------
// Keys and taps
// ---------------------------------------------------------------------------

function agentIsMac() {
  const nav = typeof navigator !== 'undefined' ? navigator : {};
  const p = (nav.userAgentData && nav.userAgentData.platform) || nav.platform || '';
  return /mac|iphone|ipad|ipod/i.test(p);
}

// Digits 1–9 pick an option of the open question. Outside a text field a
// bare digit does; in the composer, where a digit types, Alt/Option+digit
// does (Ctrl+digit on macOS too, since Option+digit types a symbol there).
function agentQuestionKey(e) {
  if (e.defaultPrevented || !agentView || !agentViewOpen()) return;
  const view = agentView;
  const state = agentComposerState(view);
  if (state.mode !== 'question') return;
  const panel = document.getElementById('agent-question');
  if (!panel || panel.hidden) return;
  const target = e.target;
  const input = document.getElementById('agent-input');
  let digit = NaN;
  if (target === input) {
    if (e.metaKey || e.shiftKey) return;
    // Alt+digit, or Ctrl+digit on macOS, where Option+digit types a
    // character (¡, ™, £…) that the answer may want.
    const mac = agentIsMac();
    const chord = mac ? e.ctrlKey && !e.altKey : e.altKey && !e.ctrlKey;
    if (!chord) return;
    const m = /^Digit([1-9])$/.exec(e.code || '');
    if (!m) return;
    digit = Number(m[1]);
  } else {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    if (target && (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.tagName === 'SELECT'
      || target.isContentEditable)) return;
    if (target && target.closest && target.closest('[role="dialog"], [aria-modal="true"], [role="menu"]')) return;
    if (document.querySelector('.text-prompt-backdrop, .modal-dialog-backdrop')) return;
    digit = Number(e.key);
  }
  if (!(digit >= 1 && digit <= 9)) return;
  const req = state.request;
  const draft = agentQuestionDraft(req);
  const q = req.questions[draft.index];
  const option = q && (q.options || [])[digit - 1];
  if (!option) return;
  e.preventDefault();
  if (e.repeat) return;
  agentPickOption(req.request_id, q.id, option.label);
}

// A tap outside an open "…" menu closes it; so does Escape.
function agentRequestPointer(e) {
  const t = e.target;
  if (t && t.closest && t.closest('.agent-request-more')) return;
  agentCloseRequestMenus();
}

if (typeof document !== 'undefined' && document.addEventListener) {
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      const open = [...document.querySelectorAll(AGENT_REQUEST_MENUS)].find((m) => !m.hidden);
      if (open) { agentCloseRequestMenus(); e.preventDefault(); return; }
    }
    agentQuestionKey(e);
  });
  document.addEventListener('pointerdown', agentRequestPointer, true);
  document.addEventListener('click', agentRequestPointer, true);
}
