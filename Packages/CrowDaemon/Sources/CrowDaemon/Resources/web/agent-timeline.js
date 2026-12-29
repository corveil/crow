'use strict';
// Crow web UI — SDK session timeline (crow#1626): an SDK session's items as
// rows. agent-view.js owns the subscription and the DOM; this file turns the
// items it holds into rows and draws them.
//
// The derivation is pure, so tests drive it without a DOM:
//   agentBuildTimeline(model) → rows
//   agentMarkdownBlocks(text) → the text cut at block boundaries, or null
//   agentToolLabel(item), agentGroupSummary(items), agentFormatDuration(ms)
//
// Rows, in order:
//   - a turn the agent began because a background task ended opens with its
//     label, "Woke when `make` finished" (agent-background.js, crow#1698);
//   - each turn's messages; adjacent tool calls (and thinking) of one turn
//     group into one row, and a group of one shows that call in place;
//   - a finished turn folds its work into "Worked for {duration}" ("You
//     stopped after {duration}" when interrupted, "Continued for {duration}"
//     after a steer), with its final reply left outside the fold;
//   - while a run is active: a live "Thinking" row when nothing is in
//     progress. In a subagent's thread, "Working for {timer}" follows it at
//     the very end and times the subagent. The main thread has no such row
//     (crow#1687): the status line above the composer (agent-view.js) is its
//     one working indicator, with `doing_now` and the session's timer.
//
// Drawing goes through a registry, `agentRowRenderers[type] = (row, ctx) =>
// Node`, so typed rows (diffs, subagents, approvals) can register their own
// renderer from their own file. An unknown type draws the generic row. A
// type's signature can be registered too (`agentRowSigs`).
//
// Threads (crow#1629): a subagent's own items name its task tool call as
// their `parent_item_id`. The model's `thread` picks which thread the rows
// show: the main one (null) or a subagent's. A thread never shows another's
// items; a subagent's launch shows in its parent's thread as the row
// agent-subagents.js builds (`agentSubagentRow`, `agentSubagentGroupRow`).
//
// Typed tool rows (agent-tools.js, crow#1628) draw through `tool` and `call`.
// A task list (`todo_list`) is never a row: the Tasks panel shows it.
//
// Components (agent-components.js, crow#1638) stay out of a finished turn's
// fold, one per key; the `show_component` calls that showed them don't draw.

const AGENT_TERMINAL_TURN = new Set(['completed', 'interrupted', 'failed', 'cancelled']);
// An item the agent is still working on. `waiting` (blocked on the operator)
// is not progress: the run shows a still "Thinking" row while it waits.
const AGENT_IN_PROGRESS = new Set(['running', 'pending']);
const AGENT_OPEN_ITEM = new Set(['running', 'pending', 'waiting']);

// ---------------------------------------------------------------------------
// Durations
// ---------------------------------------------------------------------------

// "45s", "1m 05s", "2h 03m". Empty for a negative or unknown span.
function agentFormatDuration(ms) {
  if (typeof ms !== 'number' || !(ms >= 0)) return '';
  const total = Math.floor(ms / 1000);
  if (total < 60) return total + 's';
  const m = Math.floor(total / 60);
  const s = total % 60;
  if (m < 60) return m + 'm ' + String(s).padStart(2, '0') + 's';
  return Math.floor(m / 60) + 'h ' + String(m % 60).padStart(2, '0') + 'm';
}

function agentTime(iso) {
  if (!iso) return null;
  const t = Date.parse(iso);
  return Number.isNaN(t) ? null : t;
}

// ---------------------------------------------------------------------------
// Markdown, one block at a time
//
// While a reply streams, only its last block changes, so only that block is
// rendered again. The text is cut at blank lines that close every open block,
// and each piece renders exactly as it would inside the whole text. Syntax
// that ties blocks together returns null, which means "render the whole
// text": reference definitions, raw HTML, footnotes and repeated headings.
// ---------------------------------------------------------------------------

const AGENT_MD_WHOLE = /^ {0,3}<[A-Za-z!?/]|\[\^/m;
const AGENT_MD_REFERENCE = /^[ \t]*(?:(?:>|[-*+](?=[ \t])|\d{1,9}[.)](?=[ \t]))[ \t]*)*\[(?:\\[\s\S]|[^[\]\\])+\]:/m;
// A backtick fence's info string can't hold a backtick ("```a``` x" is code).
const AGENT_MD_FENCE = /^ {0,3}(`{3,}(?![^`\n]*`)|~{3,})/;
const AGENT_MD_BLANK = /^[ \t]*$/;
// After a blank line these still continue the block above: indented content
// or another list item.
const AGENT_MD_CONTINUES = /^(?:[ \t]|(?:[-*+]|\d{1,9}[.)])(?:[ \t]|$))/;
const AGENT_MD_HEADING = /^(?:[ \t]*(?:>|[-*+](?=[ \t])|\d{1,9}[.)](?=[ \t])))*[ \t]*#{1,6}(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$/;

function agentMarkdownBlocks(text) {
  const src = String(text == null ? '' : text);
  if (src.includes('\r') || src.startsWith('﻿')
    || AGENT_MD_WHOLE.test(src) || AGENT_MD_REFERENCE.test(src)) return null;
  const blocks = [];
  const headings = new Set();
  let blockStart = 0;
  let lineStart = 0;
  let fence = null;
  let fenceIndent = 0;
  let afterBlank = false;
  for (const line of src.split('\n')) {
    const opener = (AGENT_MD_FENCE.exec(line) || [])[1];
    if (fence !== null) {
      // A line left of an indented fence may end the list item around it.
      if (/\S/.test(line.slice(0, fenceIndent))) return null;
      if (opener && opener[0] === fence[0] && opener.length >= fence.length
        && AGENT_MD_BLANK.test(line.slice(line.indexOf(opener) + opener.length))) fence = null;
    } else if (AGENT_MD_BLANK.test(line)) {
      afterBlank = true;
    } else {
      const heading = AGENT_MD_HEADING.exec(line);
      if (heading && heading[1]) {
        const key = heading[1].trim().toLowerCase();
        if (headings.has(key)) return null;
        headings.add(key);
      }
      if (afterBlank && lineStart > blockStart && !AGENT_MD_CONTINUES.test(line)) {
        blocks.push(src.slice(blockStart, lineStart));
        blockStart = lineStart;
      }
      afterBlank = false;
      if (opener) { fence = opener; fenceIndent = line.indexOf(opener); }
    }
    lineStart += line.length + 1;
  }
  blocks.push(src.slice(blockStart));
  return blocks;
}

// markdown-it 14.1.1, vendored at /markdown-it.min.js, with the Chat view's
// options: raw HTML escaped, links limited to http(s)/mailto and opened in a
// new tab, remote images shown as links (the CSP blocks them anyway). Unlike
// Chat, an image or video in the session's artifact folder is shown in place.
// Loaded on first use; an already-loaded copy is reused.
let agentMd = null;
let agentMdLoading = false;
// Bumped when markdown arrives, so rows drawn as plain text draw again.
let agentMdGeneration = 0;

function agentMarkdown() {
  if (agentMd) return agentMd;
  if (typeof window.markdownit === 'function') {
    agentMd = agentBuildMarkdown(window.markdownit);
    agentMdGeneration += 1;
    return agentMd;
  }
  if (!agentMdLoading && typeof document !== 'undefined' && document.head) {
    agentMdLoading = true;
    const tag = document.createElement('script');
    tag.src = '/markdown-it.min.js';
    tag.onload = () => {
      if (typeof window.markdownit !== 'function') return;
      agentMd = agentBuildMarkdown(window.markdownit);
      agentMdGeneration += 1;
      if (typeof onAgentMarkdownReady === 'function') onAgentMarkdownReady();
    };
    document.head.appendChild(tag);
  }
  return null;
}

// Where the browser gets a file of a session's artifact folder that a message
// names, `{url, name, video}`, or null for any other destination. The agent
// writes the folder as `$CROW_ARTIFACTS_DIR`, as question-brief.mjs asks (the
// open view's session), or as its path, which names the session. Only a bare
// image or video name counts, as the serve route requires (Artifacts.swift):
// everything else on the machine stays out of reach.
function agentArtifactFile(src) {
  let dest;
  try { dest = decodeURIComponent(String(src == null ? '' : src).trim()); } catch (_) { return null; }
  const m = /^(?:(?:file:\/\/)?\/(?:[^\\]*\/)?crow\/artifacts\/([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})|\$CROW_ARTIFACTS_DIR|\$\{CROW_ARTIFACTS_DIR\})\/([^/\\]+)$/i.exec(dest);
  if (!m || m[2].includes('..')) return null;
  const type = /\.(?:(png|jpe?g|gif|webp|svg)|mp4|webm|mov)$/i.exec(m[2]);
  const session = m[1] || (typeof agentView !== 'undefined' && agentView ? agentView.sessionId : null);
  if (!type || !session) return null;
  return { url: '/artifacts/' + encodeURIComponent(session) + '/' + encodeURIComponent(m[2]), name: m[2], video: !type[1] };
}

// An image of the artifact folder as a button that opens it full size. One
// that can't be loaded (the folder is cleared on a restart) says so by name.
function agentImageButton(url, alt, className) {
  const button = el('button', 'agent-image ' + className);
  button.type = 'button';
  button.title = alt;
  button.setAttribute('aria-label', 'Open image: ' + alt);
  const img = document.createElement('img');
  img.alt = alt;
  img.loading = 'lazy';
  button.appendChild(img);
  agentWireImage(button);
  img.src = url;
  return button;
}

function agentWireImage(button) {
  const img = button.querySelector('img');
  button.onclick = (ev) => {
    // It may sit inside a link.
    ev.preventDefault();
    ev.stopPropagation();
    openLightbox(img.getAttribute('src'), img.alt);
  };
  // It takes its height only now: a log that follows the newest row still does.
  img.addEventListener('load', () => {
    const log = button.closest('#agent-log');
    if (log && typeof agentView !== 'undefined' && agentView && agentView.stuck) log.scrollTop = log.scrollHeight;
  });
  img.addEventListener('error', () => {
    const gone = el('span', 'agent-image-gone', img.alt + ' (image no longer available)');
    if (button.parentNode) button.parentNode.replaceChild(gone, button);
  });
}

function agentBuildMarkdown(markdownit) {
  const md = markdownit({ html: false, linkify: true, breaks: true });
  const webLink = (url) => /^(https?:|mailto:)/i.test(String(url).trim());
  md.validateLink = (url) => webLink(url) || !!agentArtifactFile(url);
  const linkOpen = md.renderer.rules.link_open
    || ((tokens, idx, opts, env, self) => self.renderToken(tokens, idx, opts));
  md.renderer.rules.link_open = (tokens, idx, opts, env, self) => {
    const file = agentArtifactFile(tokens[idx].attrGet('href'));
    if (file) tokens[idx].attrSet('href', file.url);
    tokens[idx].attrSet('target', '_blank');
    tokens[idx].attrSet('rel', 'noopener noreferrer');
    return linkOpen(tokens, idx, opts, env, self);
  };
  md.renderer.rules.image = (tokens, idx) => {
    const t = tokens[idx];
    const src = t.attrGet('src') || '';
    const file = agentArtifactFile(src);
    const alt = md.utils.escapeHtml(t.content || (file ? file.name : src));
    if (file) {
      const url = md.utils.escapeHtml(file.url);
      // Wired by agentFillMarkdown: the CSP allows no inline handler.
      return file.video
        ? '<video class="agent-md-video" controls playsinline preload="metadata" src="' + url + '" title="' + alt + '"></video>'
        : '<button type="button" class="agent-image agent-md-image" title="' + alt + '" aria-label="Open image: ' + alt
          + '"><img src="' + url + '" alt="' + alt + '" loading="lazy"></button>';
    }
    if (!webLink(src)) return alt;
    return '<a href="' + md.utils.escapeHtml(src) + '" target="_blank" rel="noopener noreferrer">' + alt + '</a>';
  };
  return md;
}

// One piece of markdown into `node`: rendered HTML (markdown-it escapes raw
// HTML), or plain text until markdown-it has loaded.
function agentFillMarkdown(node, text) {
  const md = agentMarkdown();
  // Each code block gets its own Copy (message-copy.js, crow#1739). A
  // streamed block is filled afresh whenever its source changes and kept
  // whole otherwise, so its Copy is neither lost nor doubled.
  if (md) {
    node.innerHTML = md.render(text);
    addChatCodeCopy(node);
    for (const button of node.querySelectorAll('.agent-md-image')) agentWireImage(button);
    return;
  }
  node.textContent = '';
  node.appendChild(el('p', 'agent-md-plain', text));
}

// Draws `text` into `body`. While `streaming`, each block is its own child
// and a block whose source didn't change keeps its node. Otherwise, or when
// the text can't be cut, the whole text renders at once.
function agentRenderMarkdown(body, text, streaming) {
  const state = body.__agentMd || (body.__agentMd = { whole: null, blocks: [], gen: -1 });
  const src = String(text == null ? '' : text);
  const gen = agentMdGeneration;
  const blocks = streaming ? agentMarkdownBlocks(src) : null;
  if (!blocks) {
    if (state.whole === src && state.gen === gen) return;
    agentFillMarkdown(body, src);
    // agentFillMarkdown may have just loaded markdown-it.
    state.whole = src; state.blocks = []; state.gen = agentMdGeneration;
    return;
  }
  if (state.whole !== null || state.gen !== gen) {
    body.textContent = '';
    state.whole = null; state.blocks = []; state.gen = gen;
  }
  blocks.forEach((block, i) => {
    const held = state.blocks[i];
    if (held && held.src === block) return;
    const node = el('div', 'agent-md-block');
    agentFillMarkdown(node, block);
    if (held) body.replaceChild(node, held.node);
    else body.appendChild(node);
    state.blocks[i] = { src: block, node };
  });
  while (state.blocks.length > blocks.length) {
    const gone = state.blocks.pop();
    if (gone.node.parentNode === body) body.removeChild(gone.node);
  }
  state.gen = agentMdGeneration;
}

// ---------------------------------------------------------------------------
// Tool labels
// ---------------------------------------------------------------------------

// The program a shell command runs, by base name: `swift` for
// `cd Packages && FOO=1 /usr/bin/swift test`. Never its arguments.
function agentProgramName(command) {
  const wrappers = new Set(['sudo', 'env', 'time', 'nohup', 'exec', 'command']);
  for (const segment of String(command || '').split('&&')) {
    let program = null;
    for (const word of segment.split(/[ \t\n]+/)) {
      if (!word) continue;
      if (word.includes('=') && !word.startsWith('=')) continue;
      if (wrappers.has(word) || word.startsWith('-')) continue;
      program = word;
      break;
    }
    if (!program) continue;
    const trimmed = program.replace(/^["'()]+|["'()]+$/g, '');
    const base = trimmed.split('/').filter(Boolean).pop() || trimmed;
    if (!base || base === 'cd') continue;
    return base;
  }
  return null;
}

function agentBaseName(path) {
  const parts = String(path || '').split('/').filter(Boolean);
  return parts.length ? parts[parts.length - 1] : null;
}

function agentInput(item) {
  return item && item.input && typeof item.input === 'object' ? item.input : {};
}

// What a tool call does, as an action: its verb in each tense and its object.
// `key` groups calls for a group's summary.
function agentToolAction(item) {
  const name = (item && item.tool_name) || '';
  const input = agentInput(item);
  const kind = item && item.tool_kind;
  const file = (verbs, path) => Object.assign({ object: agentBaseName(path) || 'a file', file: path || null }, verbs);
  const EDIT = { key: 'edit', present: 'Editing', past: 'Edited', base: 'Edit' };
  // Held for review instead of written (the result's `staged`).
  const HELD = { key: 'held', present: 'Editing', past: 'Held an edit to', base: 'Edit' };
  const READ = { key: 'read', present: 'Reading', past: 'Read', base: 'Read' };
  const held = !!item && !!item.result && item.result.type === 'file_change' && item.result.staged === true;
  switch (name) {
    case 'Bash':
      return { key: 'command', present: 'Running', past: 'Ran', base: 'Run',
        object: agentProgramName(input.command) || 'a command' };
    case 'Edit': case 'Write': case 'MultiEdit': return file(held ? HELD : EDIT, input.file_path);
    case 'NotebookEdit': return file(EDIT, input.notebook_path);
    case 'Read': return file(READ, input.file_path);
    case 'Grep': case 'Glob':
      return { key: 'search', present: 'Searching', past: 'Searched', base: 'Search', object: '' };
    case 'WebFetch': {
      let host = null;
      try { host = new URL(String(input.url || '')).host || null; } catch (_) { host = null; }
      return { key: 'web', present: 'Fetching', past: 'Fetched', base: 'Fetch', object: host || 'a page' };
    }
    case 'WebSearch':
      return { key: 'web', present: 'Searching', past: 'Searched', base: 'Search', object: 'the web' };
    case 'TodoWrite':
      return { key: 'todo', present: 'Updating', past: 'Updated', base: 'Update', object: 'the task list' };
    // Background work (crow#1698). A Monitor is named by its description
    // alone (the row's head already says Monitor), never its command line.
    case 'Monitor': {
      const what = typeof input.description === 'string' ? input.description.trim() : '';
      return what
        ? { key: 'other', present: '', past: '', base: '', object: what }
        : { key: 'other', present: 'Watching', past: 'Watched', base: 'Watch', object: 'for events' };
    }
    case 'TaskStop': case 'KillShell': case 'KillBash':
      return { key: 'other', present: 'Stopping', past: 'Stopped', base: 'Stop', object: 'a background task' };
    case 'TaskOutput': case 'BashOutput':
      return { key: 'other', present: 'Reading', past: 'Read', base: 'Read', object: 'a background task’s output' };
    default: break;
  }
  if (name.startsWith('mcp__')) {
    const parts = name.slice(5).split('__');
    if (parts.length >= 2 && parts[0]) {
      return { key: 'mcp', present: 'Calling', past: 'Called', base: 'Call',
        object: parts[0] + ': ' + parts.slice(1).join('__') };
    }
  }
  // Any other harness's tools (Codex's `shell`, `apply_patch`, `web_search`,
  // `view_image`, crow#1873), by kind, from the contract's input fields.
  switch (kind) {
    case 'command':
      return { key: 'command', present: 'Running', past: 'Ran', base: 'Run',
        object: agentProgramName(input.command) || 'a command' };
    case 'file_change': return file(held ? HELD : EDIT, input.file_path);
    case 'file_read': return file(READ, input.file_path || input.path);
    case 'search': return { key: 'search', present: 'Searching', past: 'Searched', base: 'Search', object: '' };
    case 'web': {
      let host = null;
      try { host = input.url ? new URL(String(input.url)).host || null : null; } catch (_) { host = null; }
      return host
        ? { key: 'web', present: 'Opening', past: 'Opened', base: 'Open', object: host }
        : { key: 'web', present: 'Searching', past: 'Searched', base: 'Search', object: 'the web' };
    }
    case 'mcp': return { key: 'mcp', present: 'Calling', past: 'Called', base: 'Call', object: name || 'a tool' };
    case 'task': return { key: 'task', present: 'Running', past: 'Ran', base: 'Run', object: 'a subagent' };
    case 'question': return { key: 'question', present: 'Asking', past: 'Asked', base: 'Ask', object: 'a question' };
    default:
      return { key: 'other', present: 'Using', past: 'Used', base: 'Use', object: name || 'a tool' };
  }
}

// in_progress | done | failed | declined | stopped. A declined or stopped
// call also has `is_error` (its result is the refusal or the interrupt), so
// the status decides first.
function agentToolState(item) {
  const status = item && item.status;
  if (AGENT_OPEN_ITEM.has(status)) return 'in_progress';
  if (status === 'cancelled') return 'declined';
  if (status === 'interrupted') return 'stopped';
  if (status === 'failed' || (item && item.is_error === true)) return 'failed';
  return 'done';
}

// "Running ls" while it runs, "Ran ls" once it has. A call that failed, was
// declined or was stopped reads "Run ls", with its state beside it.
function agentToolLabel(item) {
  const a = agentToolAction(item);
  const state = agentToolState(item);
  const verb = state === 'in_progress' ? a.present : state === 'done' ? a.past : a.base;
  return [verb, a.object].filter(Boolean).join(' ');
}

// What a call still running says it is doing (the item's `progress`: a Codex
// MCP task's status, crow#1931), as one line; '' for any other call.
function agentToolProgress(item) {
  if (!item || item.kind !== 'tool_call' || agentToolState(item) !== 'in_progress') return '';
  return typeof item.progress === 'string' ? agentFirstLine(item.progress) : '';
}

const AGENT_TOOL_STATE_LABEL = {
  failed: 'Failed', declined: 'Declined', stopped: 'Stopped',
};

// The chip beside a call: Failed, Declined, Stopped, or what it waits on.
function agentToolStateLabel(item) {
  const state = agentToolState(item);
  if (state !== 'in_progress') return AGENT_TOOL_STATE_LABEL[state] || '';
  if (item.status === 'waiting') return 'Waiting';
  if (item.status === 'pending') return 'Queued';
  return '';
}

function agentPlural(n, one, many) { return n + ' ' + (n === 1 ? one : many); }

// How a finished group reads: its top two actions, by count, in the order
// they first happened. "Edited 2 files, ran 3 commands".
function agentGroupSummary(items) {
  const tools = items.filter((i) => i && i.kind === 'tool_call');
  if (!tools.length) {
    const n = items.length;
    return n === 1 ? 'Thought' : 'Thought ' + n + ' times';
  }
  const actions = new Map();
  tools.forEach((item, index) => {
    const a = agentToolAction(item);
    let entry = actions.get(a.key);
    if (!entry) { entry = { key: a.key, index, count: 0, files: new Set() }; actions.set(a.key, entry); }
    entry.count += 1;
    if (a.file) entry.files.add(a.file);
  });
  const phrase = (e) => {
    const files = e.files.size || e.count;
    switch (e.key) {
      case 'command': return 'ran ' + agentPlural(e.count, 'command', 'commands');
      case 'edit': return 'edited ' + agentPlural(files, 'file', 'files');
      case 'held': return 'held ' + agentPlural(e.count, 'edit', 'edits') + ' for review';
      case 'read': return 'read ' + agentPlural(files, 'file', 'files');
      case 'search': return e.count === 1 ? 'searched once' : 'searched ' + e.count + ' times';
      case 'web': return 'made ' + agentPlural(e.count, 'web lookup', 'web lookups');
      case 'mcp': return 'called ' + agentPlural(e.count, 'MCP tool', 'MCP tools');
      case 'task': return 'ran ' + agentPlural(e.count, 'subagent', 'subagents');
      case 'question': return 'asked ' + agentPlural(e.count, 'question', 'questions');
      case 'todo': return 'updated the task list';
      default: return 'used ' + agentPlural(e.count, 'tool', 'tools');
    }
  };
  const top = [...actions.values()]
    .sort((a, b) => b.count - a.count || a.index - b.index)
    .slice(0, 2)
    .sort((a, b) => a.index - b.index);
  const text = top.map(phrase).join(', ');
  return text.charAt(0).toUpperCase() + text.slice(1);
}

// A call's input in one line: the command, the file, the pattern or the URL,
// else its JSON.
function agentToolInputSummary(item) {
  const input = agentInput(item);
  const pick = input.command || input.file_path || input.notebook_path || input.pattern
    || input.url || input.query || input.description || input.prompt;
  let text = typeof pick === 'string' ? pick : '';
  if (!text) {
    try { text = JSON.stringify(input); } catch (_) { text = ''; }
    if (text === '{}') text = '';
  }
  text = text.replace(/\s+/g, ' ').trim();
  return text.length > 200 ? text.slice(0, 199) + '…' : text;
}

function agentFirstLine(text) {
  const line = String(text || '').split('\n').map((l) => l.trim()).find(Boolean) || '';
  return line.length > 160 ? line.slice(0, 159) + '…' : line;
}

// ---------------------------------------------------------------------------
// Items → rows
// ---------------------------------------------------------------------------

function agentIsGroupable(item) {
  if (!item) return false;
  if (item.kind === 'reasoning') return true;
  return item.kind === 'tool_call' && item.tool_kind !== 'question';
}

// Subagent launches never share a group with other work.
function agentGroupLane(item) {
  return item.kind === 'tool_call' && item.tool_kind === 'task' ? 'task' : 'work';
}

function agentItemRow(item, ctx) {
  const key = item.item_id;
  if (agentLaunchesSubagent(item) && typeof agentSubagentRow === 'function') return agentSubagentRow(item, ctx);
  switch (item.kind) {
    case 'user_message':
      // `from`: the title of the component whose button sent it.
      return { type: 'user', key, item, from: (ctx && ctx.components && ctx.components.from.get(item.item_id)) || null };
    case 'component':
      if (typeof agentComponentRow === 'function') return agentComponentRow(item, ctx);
      return { type: 'generic', key, item };
    case 'assistant_message':
      return { type: 'assistant', key, item, streaming: item.status === 'running' && ctx.live };
    case 'reasoning':
      return { type: 'reasoning', key, item, live: AGENT_OPEN_ITEM.has(item.status) && ctx.live };
    case 'tool_call':
      return { type: 'tool', key, item, live: AGENT_OPEN_ITEM.has(item.status) && ctx.live };
    case 'notice': return { type: 'notice', key, item };
    default:
      // A kind with a renderer of its own draws with it; any other is generic.
      return { type: agentRowRenderers[item.kind] && !AGENT_LAYOUT_ROWS.has(item.kind) ? item.kind : 'generic', key, item };
  }
}

function agentLaunchesSubagent(item) {
  return !!item && item.kind === 'tool_call' && item.tool_kind === 'task';
}

// A subagent's launch can be missing while its own items are loaded: the view
// starts from the main thread's newest page and pages back as the reader
// scrolls (agent-history.js, crow#1732), so a long subagent's launch can be
// older than what is loaded while its work arrives live, or its thread's own
// page was fetched by a link to it. Each launch that is missing gets
// a stand-in, placed just before its first item, so the subagent keeps its row
// and its thread. A stand-in knows no title, prompt, start or result
// (`stand_in: true`); it runs while one of its items is open. Stand-ins are
// kept per id, so an unchanged one keeps its identity, and its row its node.
const agentStandIns = new Map();
function agentWithStandIns(entries) {
  const known = new Set();
  for (const e of entries) if (e && e.item_id) known.add(e.item_id);
  const missing = new Map();
  entries.forEach((e, index) => {
    const parent = e && e.parent_item_id;
    if (!parent || known.has(parent)) return;
    let m = missing.get(parent);
    if (!m) { m = { index, turnId: e.turn_id || null, open: false }; missing.set(parent, m); }
    if (AGENT_OPEN_ITEM.has(e.status)) m.open = true;
  });
  // Only the launches missing now are kept (every caller passes the view's
  // whole list), so the cache never outgrows the view.
  for (const id of agentStandIns.keys()) if (!missing.has(id)) agentStandIns.delete(id);
  if (!missing.size) return entries;
  const before = new Map();
  for (const [id, m] of missing) {
    const status = m.open ? 'running' : 'idle';
    const sig = m.turnId + '|' + status;
    let held = agentStandIns.get(id);
    if (!held || held.sig !== sig) {
      held = { sig, item: { item_id: id, turn_id: m.turnId, kind: 'tool_call', tool_name: 'Task',
        tool_kind: 'task', status, input: {}, stand_in: true } };
      agentStandIns.set(id, held);
    }
    if (!before.has(m.index)) before.set(m.index, []);
    before.get(m.index).push(held.item);
  }
  const out = [];
  entries.forEach((e, index) => {
    for (const standIn of before.get(index) || []) out.push(standIn);
    out.push(e);
  });
  return out;
}

// Row types the layout makes, never an item's kind. A file that makes rows
// of its own adds their types.
const AGENT_LAYOUT_ROWS = new Set([
  'user', 'assistant', 'tool', 'tool-group', 'viewed-images', 'call', 'fold', 'turn-error',
  'thinking-live', 'working', 'generic',
]);

// The images a group's calls opened, each once: the runner kept them in the
// session's artifact folder (image-files.mjs). They get a row of their own
// under the group, so they show while it is closed.
function agentViewedImages(items) {
  const byName = new Map();
  for (const item of items) {
    if (item.kind !== 'tool_call' || !Array.isArray(item.images)) continue;
    const input = agentInput(item);
    for (const image of item.images) {
      if (!image || typeof image.name !== 'string' || !image.name || byName.has(image.name)) continue;
      byName.set(image.name, { name: image.name, label: agentBaseName(input.file_path || input.path) || image.name });
    }
  }
  return [...byName.values()];
}

// Adjacent tool calls and thinking of one turn become one group; a group of
// one shows that item in place. `ctx.live` is true inside the active turn.
function agentGroupRows(entries, ctx) {
  const rows = [];
  let group = [];
  const flush = () => {
    if (!group.length) return;
    if (group.length === 1) {
      rows.push(agentItemRow(group[0], ctx));
    } else if (agentGroupLane(group[0]) === 'task' && typeof agentSubagentGroupRow === 'function') {
      rows.push(agentSubagentGroupRow(group.slice(), ctx));
    } else {
      const live = ctx.live && group.some((i) => AGENT_OPEN_ITEM.has(i.status));
      const failed = group.some((i) => i.kind === 'tool_call' && agentToolState(i) === 'failed');
      let header;
      let progress = '';
      if (live) {
        const current = group.filter((i) => AGENT_OPEN_ITEM.has(i.status)).pop();
        // Progress is this call's own, so the header names the call beside it.
        progress = agentToolProgress(current);
        header = (!progress && ctx.doingNow) || (current.kind === 'reasoning' ? 'Thinking' : agentToolLabel(current));
      } else {
        header = agentGroupSummary(group);
      }
      rows.push({
        type: 'tool-group', key: 'group:' + group[0].item_id, items: group.slice(), live, failed, header, progress,
        children: group.map((i) => (i.kind === 'reasoning'
          ? { type: 'reasoning', key: i.item_id, item: i, live: ctx.live && AGENT_OPEN_ITEM.has(i.status) }
          : { type: 'call', key: i.item_id, item: i, live: ctx.live && AGENT_OPEN_ITEM.has(i.status) })),
      });
    }
    const images = agentViewedImages(group);
    if (images.length) rows.push({ type: 'viewed-images', key: 'images:' + group[0].item_id, images });
    group = [];
  };
  for (const item of entries) {
    if (agentIsGroupable(item)) {
      const prev = group[group.length - 1];
      if (prev && (prev.turn_id !== item.turn_id || agentGroupLane(prev) !== agentGroupLane(item))) flush();
      group.push(item);
    } else {
      flush();
      rows.push(agentItemRow(item, ctx));
    }
  }
  flush();
  return rows;
}

function agentIsSteer(item) {
  return item && item.kind === 'user_message' && item.delivery === 'steer' && !item.parent_item_id;
}

// A finished turn: its opening message, then each stretch of work folded,
// with the steers that split it shown between, then the final reply. The
// components a stretch showed come right after its fold: they are for the
// operator to act on, not work to fold away.
function agentFoldTurn(turnId, entries, turn, ctx) {
  const rows = [];
  let i = 0;
  // The message that opened the turn stays visible.
  while (i < entries.length && entries[i].kind === 'user_message' && !agentIsSteer(entries[i])) {
    rows.push(agentItemRow(entries[i], ctx));
    i += 1;
  }
  const rest = entries.slice(i);
  // The final reply: the thread's last entry in the turn, when it is a reply.
  let finalReply = null;
  for (let k = rest.length - 1; k >= 0; k--) {
    const e = rest[k];
    if (e.kind === 'notice') continue;
    if (e.kind === 'assistant_message') finalReply = e;
    break;
  }
  const segments = [{ steer: null, entries: [] }];
  for (const e of rest) {
    if (e === finalReply) continue;
    if (agentIsSteer(e)) { segments.push({ steer: e, entries: [] }); continue; }
    segments[segments.length - 1].entries.push(e);
  }
  const turnStart = agentTime(turn && turn.started_at);
  const turnEnd = agentTime(turn && turn.ended_at);
  const interrupted = !!turn && turn.status === 'interrupted';
  segments.forEach((seg, index) => {
    if (seg.steer) rows.push(agentItemRow(seg.steer, ctx));
    if (!seg.entries.length) return;
    const shown = seg.entries.filter((e) => e.kind === 'component');
    const work = shown.length ? seg.entries.filter((e) => e.kind !== 'component') : seg.entries;
    const last = index === segments.length - 1;
    let ms = null;
    if (segments.length === 1 && turn && typeof turn.duration_ms === 'number') {
      ms = turn.duration_ms;
    } else {
      const start = index === 0 ? turnStart : agentTime(seg.steer && (seg.steer.started_at || seg.steer.completed_at));
      const next = segments[index + 1];
      const end = last ? turnEnd : agentTime(next && next.steer && (next.steer.started_at || next.steer.completed_at));
      if (start != null && end != null && end >= start) ms = end - start;
    }
    const d = agentFormatDuration(ms);
    let label;
    if (last && interrupted) label = d ? 'You stopped after ' + d : 'You stopped';
    else if (index === 0) label = d ? 'Worked for ' + d : 'Worked';
    else label = d ? 'Continued for ' + d : 'Continued';
    if (work.length) {
      rows.push({
        type: 'fold', key: 'fold:' + turnId + ':' + index, label,
        interrupted: last && interrupted,
        children: agentGroupRows(work, ctx),
      });
    }
    for (const c of shown) rows.push(agentItemRow(c, ctx));
  });
  if (finalReply) rows.push(agentItemRow(finalReply, ctx));
  if (turn && turn.status === 'failed') {
    rows.push({ type: 'turn-error', key: 'turn-error:' + turnId, turn });
  }
  return rows;
}

// The model the view holds:
//   entries      items (and notices) in the order the session first saw them,
//                every thread's
//   thread       null for the main thread, or the item id of the subagent
//                whose thread the rows show
//   turns        Map turn_id → { status, started_at, ended_at, duration_ms,
//                failure, cause }
//   doingNow     the session's `doing_now` (crowd's, from list-sessions)
//   workingSince the session's `working_since`
//   approvalPending  a request is open
//   requests     the open requests, for the subagent rows that wait on one
//   queue        crowd's queued messages (`agent_queue.entries`)
//   tasks        Map task_id → the latest task snapshot (crow#1695): a
//                subagent row's progress and a wake's label read it
function agentBuildTimeline(model) {
  // Task lists stay out of the timeline (the Tasks panel shows the latest).
  let listed = ((model && model.entries) || []).filter((e) => e && e.kind !== 'todo_list');
  // Components: which is the newest of its key, which buttons sent what, and
  // the calls that showed one, which don't draw.
  const components = typeof agentComponentIndex === 'function'
    ? agentComponentIndex(listed, model && model.queue) : null;
  if (components && components.hidden.size) listed = listed.filter((e) => !components.hidden.has(e.item_id));
  const all = agentWithStandIns(listed);
  const thread = (model && model.thread) || null;
  const turns = (model && model.turns) || new Map();
  // Each subagent's own items, for its row's progress line.
  const children = new Map();
  for (const e of all) {
    if (!e || !e.parent_item_id) continue;
    if (!children.has(e.parent_item_id)) children.set(e.parent_item_id, []);
    children.get(e.parent_item_id).push(e);
  }
  const entries = all.filter((e) => e && (e.parent_item_id || null) === thread);
  // Each launching call's task (crow#1695): a subagent row's progress.
  const tasks = model && model.tasks && typeof model.tasks.values === 'function' ? model.tasks : null;
  const taskOf = new Map();
  if (tasks) for (const t of tasks.values()) if (t && t.item_id) taskOf.set(t.item_id, t);
  const base = { children, requests: (model && model.requests) || [], items: all, thread, components, taskOf };
  const { activeTurnId, active: runActive } = agentActiveRun(turns, model && model.workingSince);
  // A turn the agent began because a task ended is labelled (crow#1698), in
  // the main thread, where the task's notification arrived.
  const wakeRow = (turnId) => {
    if (thread || !turnId || typeof agentWakeRow !== 'function') return null;
    const turn = turns.get(turnId);
    return turn ? agentWakeRow(turnId, turn, model, typeof agentItemIndex === 'function' ? agentItemIndex(all) : null) : null;
  };

  // Blocks: one per turn, in the order the session first saw it.
  const blocks = [];
  const byKey = new Map();
  for (const e of entries) {
    const key = e.turn_id ? 'turn:' + e.turn_id : 'loose:' + e.item_id;
    let block = byKey.get(key);
    if (!block) { block = { turnId: e.turn_id || null, entries: [] }; byKey.set(key, block); blocks.push(block); }
    block.entries.push(e);
  }

  let rows = [];
  const live = Object.assign({}, base, { live: true, doingNow: (model && model.doingNow) || null });
  const still = Object.assign({}, base, { live: false });
  for (const block of blocks) {
    const turn = block.turnId ? turns.get(block.turnId) : null;
    const wake = wakeRow(block.turnId);
    if (wake) rows.push(wake);
    if (turn && AGENT_TERMINAL_TURN.has(turn.status) && block.turnId !== activeTurnId) {
      rows.push(...agentFoldTurn(block.turnId, block.entries, turn, still));
    } else {
      // The active run never folds, and neither does a turn whose end we
      // haven't seen.
      const isActive = block.turnId != null && block.turnId === activeTurnId;
      rows.push(...agentGroupRows(block.entries, isActive ? live : still));
    }
  }
  if (components) rows = agentComponentCollapse(rows);

  if (runActive) {
    const activeEntries = activeTurnId ? (byKey.get('turn:' + activeTurnId) || { entries: [] }).entries : [];
    // A wake whose turn has nothing to show yet is labelled above its
    // Thinking row.
    const wake = activeTurnId && !byKey.has('turn:' + activeTurnId) ? wakeRow(activeTurnId) : null;
    if (wake) rows.push(wake);
    const busy = activeEntries.some((e) => AGENT_IN_PROGRESS.has(e.status)
      && e.kind !== 'user_message' && e.kind !== 'todo_list' && e.kind !== 'notice');
    // While something is in progress the row stands by: it keeps its place,
    // unseen, so the log's end doesn't move as calls start and finish
    // (crow#1898).
    rows.push({ type: 'thinking-live', key: 'thinking-live', standby: busy, shimmer: !(model && model.approvalPending) });
    // Only a subagent's thread: its timer is the subagent's own, which the
    // status line doesn't show. The main thread's is the status line's.
    if (thread) rows.push({ type: 'working', key: 'working', since: (model && model.workingSince) || null });
  }
  return rows;
}

// The run at work, from the turns and the session's `working_since`:
// { activeTurnId, active }. The active turn is the newest one that hasn't
// ended; a turn queued behind it is open too, but isn't the one at work. The
// run is active while such a turn is open, and before the first turn event
// lands (crowd is getting the runner ready) unless a turn has ended since the
// session went busy. The timeline and the status line both read it.
function agentActiveRun(turns, workingSince) {
  let activeTurnId = null;
  let queuedTurnId = null;
  let latestEnd = null;
  for (const [id, t] of turns || []) {
    if (!t) continue;
    if (!AGENT_TERMINAL_TURN.has(t.status)) {
      if (t.status === 'queued') queuedTurnId = id;
      else activeTurnId = id;
    }
    const end = agentTime(t.ended_at);
    if (end != null && (latestEnd == null || end > latestEnd)) latestEnd = end;
  }
  if (activeTurnId == null) activeTurnId = queuedTurnId;
  const since = agentTime(workingSince);
  const active = activeTurnId != null || (since != null && !(latestEnd != null && latestEnd >= since));
  return { activeTurnId, active };
}

// A row's signature: when it is unchanged the view keeps the row's node.
// Item snapshots are replaced, never mutated, so an item's identity says
// whether it changed.
const agentItemStamps = new WeakMap();
let agentNextStamp = 1;
function agentStamp(item) {
  if (!item || typeof item !== 'object') return '0';
  let s = agentItemStamps.get(item);
  if (!s) { s = agentNextStamp++; agentItemStamps.set(item, s); }
  return String(s);
}

// Signatures of row types registered from other files: type → (row) => string.
const agentRowSigs = {};

function agentRowSig(row) {
  if (typeof agentRowSigs[row.type] === 'function') return agentRowSigs[row.type](row);
  switch (row.type) {
    case 'tool-group':
      return [row.header, row.live, row.failed, row.items.map(agentStamp).join(',')].join('|');
    case 'viewed-images': return JSON.stringify(row.images);
    case 'fold': return row.label;
    case 'turn-error': return JSON.stringify(row.turn && row.turn.failure || null);
    case 'thinking-live': return row.shimmer + '|' + !!row.standby;
    case 'working': return String(row.since);
    case 'assistant': return agentStamp(row.item) + '|' + row.streaming + '|' + agentMdGeneration;
    case 'user': return agentStamp(row.item) + '|' + (row.from || '');
    default: return agentStamp(row.item) + '|' + !!row.live + '|' + !!row.streaming;
  }
}

// ---------------------------------------------------------------------------
// Renderers: agentRowRenderers[type] = (row, ctx) => Node
//
// ctx.previous   the node this row's key drew last time, or null; a renderer
//                may update it and return it
// ctx.key        the row's key in the view (unique, stable)
// ctx.isOpen(key) / ctx.setOpen(key, open)   whether a fold or group is open
// ctx.renderChildren(container, rows)        draws nested rows
// ---------------------------------------------------------------------------

const agentRowRenderers = {};

function agentRenderRow(row, ctx) {
  const renderer = agentRowRenderers[row.type] || agentRowRenderers.generic;
  try {
    return renderer(row, ctx);
  } catch (e) {
    console.error('agent row ' + row.type, e);
    return agentRowRenderers.generic(row, ctx);
  }
}

// A collapsible row whose open state survives redraws.
function agentDetails(className, ctx) {
  const d = document.createElement('details');
  d.className = className;
  d.open = !!(ctx && ctx.isOpen && ctx.isOpen(ctx.key));
  d.addEventListener('toggle', () => { if (!d.__drawnInto && ctx && ctx.setOpen) ctx.setOpen(ctx.key, d.open); });
  return d;
}

// The row's node: the one it drew last time, updated to read as `fresh`, or
// `fresh` itself for a first draw or another element (crow#1898, dom-morph.js).
// So a tool row that finishes, or a group that gains a call, keeps its node,
// its open state and the parts that didn't change.
function agentRedraw(ctx, fresh) {
  const held = ctx && ctx.previous;
  if (!held || !domMorph(held, fresh)) return fresh;
  // A <details> made open still fires `toggle` after it is dropped.
  fresh.__drawnInto = held;
  return held;
}

// A message's chip row: its time (#1738) and its Copy (crow#1739), as Chat's
// bubbles have them (#1537, CROW-1392). chat.js formats the time
// (chatMessageTime) and draws it (chatMessageTimeNode); message-copy.js makes
// the Copy chip and the desktop right-click menu (Copy, Copy as markdown).
// Labels are CSS content, so a selection or a copy never picks them up. The
// row comes before the body: floated into the top-right corner on desktop,
// under the text on touch (agent-view.css .agent-msg-actions).
//
// The Copy chip is made once per node and copies `getSource()`, the message as
// written (its source markdown); null leaves right-click to the browser (a
// reply still streaming, whose chip CSS also hides). `text` says whether there
// is anything to copy at all. The time node is kept while it reads the same,
// so a streaming reply's redraws keep a tapped full date open. With neither a
// time nor text, the row is hidden.
function agentMessageActions(node, body, ts, text, getSource) {
  let row = node.querySelector(':scope > .agent-msg-actions');
  if (!row) {
    row = el('div', 'agent-msg-actions');
    node.insertBefore(row, body);
  }
  if (!node.__agentCopy) {
    node.__agentCopy = chatCopyButton('chat-chip chat-copy chat-msg-copy', 'Copy message as markdown',
      () => getSource() || '');
    row.appendChild(node.__agentCopy);
    messageCopyMenu(node, getSource);
  }
  node.__agentCopy.hidden = !text;
  const t = typeof chatMessageTime === 'function' ? chatMessageTime(ts) : null;
  const held = row.querySelector(':scope > .chat-msg-time');
  if (!t) {
    if (held) held.remove();
  } else if (!(held && held.getAttribute('datetime') === t.iso && held.dataset.time === t.time
    && (held.dataset.date || '') === t.date)) {
    const fresh = chatMessageTimeNode(t);
    if (held) row.replaceChild(fresh, held);
    else row.insertBefore(fresh, row.firstChild);
  }
  row.hidden = !t && !text;
}

agentRowRenderers.user = (row) => {
  const item = row.item;
  const node = el('div', 'agent-msg agent-user');
  node.dataset.itemId = item.item_id;
  const text = item.text || '';
  const body = el('div', 'agent-msg-body');
  body.appendChild(el('p', null, text));
  node.appendChild(body);
  // When it was sent: `started_at`, also for one still queued (when you sent it).
  agentMessageActions(node, body, item.started_at, text, () => text || null);
  // Sent by a component's button (crow#1638).
  if (row.from) node.appendChild(el('div', 'agent-msg-meta agent-msg-from', 'from ' + row.from));
  // An image uploaded to the session's artifact folder (crow#1631) names
  // its file there: shown from GET /artifacts/<session>/<name>. Others are
  // counted.
  const images = Array.isArray(item.images) ? item.images : [];
  const sessionId = typeof agentView !== 'undefined' && agentView ? agentView.sessionId : null;
  const named = sessionId ? images.filter((i) => i && typeof i.name === 'string' && i.name) : [];
  if (named.length) {
    const thumbs = el('div', 'agent-msg-thumbs');
    for (const image of named) {
      const src = '/artifacts/' + encodeURIComponent(sessionId) + '/' + encodeURIComponent(image.name);
      const link = el('a', 'agent-msg-thumb-link');
      link.href = src;
      link.target = '_blank';
      link.rel = 'noopener';
      const img = document.createElement('img');
      img.className = 'agent-msg-thumb';
      img.src = src;
      img.alt = image.name;
      img.loading = 'lazy';
      link.appendChild(img);
      thumbs.appendChild(link);
    }
    node.appendChild(thumbs);
  }
  const unnamed = images.length - named.length;
  if (unnamed) node.appendChild(el('div', 'agent-msg-meta', agentPlural(unnamed, 'image', 'images')));
  if (item.status === 'pending') node.appendChild(el('div', 'agent-msg-meta', 'Queued'));
  else if (item.status === 'cancelled') node.appendChild(el('div', 'agent-msg-meta', 'Not sent'));
  else if (item.delivery === 'steer') node.appendChild(el('div', 'agent-msg-meta', 'Sent while working'));
  if (item.status === 'pending' || item.status === 'cancelled') node.classList.add('agent-msg-muted');
  return node;
};

// The reply keeps its node while it streams, so finished blocks keep theirs,
// and its chip row is kept too. Its time is when it finished, or when it
// began while it streams. Its Copy reads the text of the latest render; while
// it streams the chip is hidden (agent-view.css) and right-click is the
// browser's own: Copy appears once the reply is whole.
agentRowRenderers.assistant = (row, ctx) => {
  let node = ctx && ctx.previous;
  if (!node || !node.classList.contains('agent-assistant')) {
    node = el('div', 'agent-msg agent-assistant');
    node.appendChild(el('div', 'agent-msg-body agent-md'));
  }
  const body = node.querySelector(':scope > .agent-msg-body');
  const text = row.item.text || '';
  node.dataset.itemId = row.item.item_id;
  node.__agentSource = text;
  node.classList.toggle('streaming', !!row.streaming);
  agentMessageActions(node, body, row.item.completed_at || row.item.started_at, text,
    () => (node.classList.contains('streaming') || !node.__agentSource ? null : node.__agentSource));
  agentRenderMarkdown(body, text, !!row.streaming);
  return node;
};

agentRowRenderers.reasoning = (row, ctx) => {
  const item = row.item;
  const label = row.live ? 'Thinking' : 'Thought';
  const text = String(item.text || '').trim();
  if (!text) {
    const node = el('div', 'agent-row agent-reasoning' + (row.live ? ' live' : ''));
    node.appendChild(el('span', 'agent-row-label', label));
    return agentRedraw(ctx, node);
  }
  const d = agentDetails('agent-row agent-reasoning' + (row.live ? ' live' : ''), ctx);
  const sum = el('summary', 'agent-row-summary');
  sum.appendChild(el('span', 'agent-row-label', label));
  sum.appendChild(el('span', 'agent-row-preview', agentFirstLine(text)));
  d.appendChild(sum);
  d.appendChild(el('div', 'agent-reasoning-text', text));
  return agentRedraw(ctx, d);
};

function agentCallBody(item) {
  const frag = document.createDocumentFragment();
  const input = agentToolInputSummary(item);
  if (input) frag.appendChild(el('div', 'agent-call-input', input));
  if (item.output_text) {
    const pre = el('pre', 'agent-call-output' + (agentToolState(item) === 'failed' ? ' error' : ''), item.output_text);
    frag.appendChild(pre);
    if (item.output_truncated) frag.appendChild(el('div', 'agent-call-note', 'Output cut short'));
  }
  return frag;
}

function agentStateChip(item) {
  const text = agentToolStateLabel(item);
  return text ? el('span', 'agent-chip agent-chip-' + agentToolState(item), text) : null;
}

// One call, in place: its label, and its input and output when opened.
agentRowRenderers.tool = (row, ctx) => {
  const item = row.item;
  const state = agentToolState(item);
  const d = agentDetails('agent-row agent-tool state-' + state + (row.live ? ' live' : ''), ctx);
  d.dataset.itemId = item.item_id;
  const sum = el('summary', 'agent-row-summary');
  sum.appendChild(el('span', 'agent-row-label', agentToolLabel(item)));
  const chip = agentStateChip(item);
  if (chip) sum.appendChild(chip);
  d.appendChild(sum);
  const body = el('div', 'agent-row-body');
  body.appendChild(agentCallBody(item));
  d.appendChild(body);
  return agentRedraw(ctx, d);
};

// One call inside an open group: its name, input, state and output.
agentRowRenderers.call = (row, ctx) => {
  const item = row.item;
  const node = el('div', 'agent-call state-' + agentToolState(item) + (row.live ? ' live' : ''));
  node.dataset.itemId = item.item_id;
  const head = el('div', 'agent-call-head');
  head.appendChild(el('span', 'agent-call-name', item.tool_name || 'Tool'));
  head.appendChild(el('span', 'agent-call-label', agentToolLabel(item)));
  const chip = agentStateChip(item);
  if (chip) head.appendChild(chip);
  node.appendChild(head);
  node.appendChild(agentCallBody(item));
  return agentRedraw(ctx, node);
};

// `extra` is what agent-tools.js adds after the label. The group's calls draw
// into its body (`__agentBody`), so a redraw leaves the body alone.
agentRowRenderers['tool-group'] = (row, ctx, extra) => {
  const d = agentDetails('agent-row agent-group' + (row.live ? ' live' : '') + (row.failed ? ' failed' : ''), ctx);
  const sum = el('summary', 'agent-row-summary');
  sum.appendChild(el('span', 'agent-row-label', row.header));
  if (row.progress) sum.appendChild(el('span', 'agent-row-preview', row.progress));
  if (extra) sum.appendChild(extra);
  sum.appendChild(el('span', 'agent-row-count', String(row.items.length)));
  if (row.failed) sum.appendChild(el('span', 'agent-chip agent-chip-failed', 'Failed'));
  d.appendChild(sum);
  const body = domMorphMark(el('div', 'agent-row-body agent-group-body'), 'children');
  d.appendChild(body);
  d.__agentBody = body;
  return agentRedraw(ctx, d);
};

// Redrawn into its node, so an image already there isn't asked for again.
agentRowRenderers['viewed-images'] = (row, ctx) => {
  const sessionId = typeof agentView !== 'undefined' && agentView ? agentView.sessionId : null;
  const node = el('div', 'agent-viewed-images');
  if (!sessionId) return node;
  for (const image of row.images) {
    node.appendChild(agentImageButton('/artifacts/' + encodeURIComponent(sessionId) + '/' + encodeURIComponent(image.name),
      image.label, 'agent-viewed-image'));
  }
  return agentRedraw(ctx, node);
};

agentRowRenderers.fold = (row, ctx) => {
  const d = agentDetails('agent-fold' + (row.interrupted ? ' interrupted' : ''), ctx);
  const sum = el('summary', 'agent-fold-summary');
  sum.appendChild(el('span', 'agent-fold-label', row.label));
  d.appendChild(sum);
  const body = el('div', 'agent-fold-body');
  d.appendChild(body);
  d.__agentBody = body;
  return d;
};

agentRowRenderers['turn-error'] = (row) => {
  const f = (row.turn && row.turn.failure) || {};
  return el('div', 'agent-row agent-turn-error', 'Failed: ' + (f.message || 'the turn ended in an error'));
};

agentRowRenderers.notice = (row) => {
  const item = row.item;
  return el('div', 'agent-notice' + (item.level ? ' level-' + item.level : ''), item.text || item.code || 'Notice');
};

agentRowRenderers['thinking-live'] = (row, ctx) => {
  const node = el('div', 'agent-row agent-thinking-live' + (row.shimmer ? ' shimmer' : '') + (row.standby ? ' standby' : ''));
  node.appendChild(el('span', 'agent-row-label', 'Thinking'));
  return agentRedraw(ctx, node);
};

// A subagent's thread's "Working for" row (the main thread's working
// indicator is the status line). The timer's text is written by
// agent-view.js's shared tick, never by a redraw.
agentRowRenderers.working = (row) => {
  const node = el('div', 'agent-working');
  node.appendChild(el('span', 'agent-working-dot'));
  if (!row.since) { node.appendChild(el('span', null, 'Working…')); return node; }
  const label = el('span', null, 'Working for ');
  const t = el('span', 'agent-timer', agentFormatDuration(Date.now() - (agentTime(row.since) || Date.now())));
  t.dataset.since = row.since;
  label.appendChild(t);
  node.appendChild(label);
  return node;
};

// Anything else, including item kinds this build doesn't know: one line.
agentRowRenderers.generic = (row) => {
  const item = row.item || {};
  const node = el('div', 'agent-row agent-generic');
  let label = item.kind ? String(item.kind).replace(/_/g, ' ') : row.type;
  if (item.kind === 'tool_call') label = agentToolLabel(item);
  if (item.parent_item_id) label = 'Subagent · ' + label;
  node.appendChild(el('span', 'agent-row-label', label));
  const preview = agentFirstLine(item.text);
  if (preview) node.appendChild(el('span', 'agent-row-preview', preview));
  return node;
};
