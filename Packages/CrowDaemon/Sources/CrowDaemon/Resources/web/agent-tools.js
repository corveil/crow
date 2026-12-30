'use strict';
// Crow web UI — typed tool rows for SDK sessions (crow#1628). agent-timeline.js
// draws a tool call as one generic row; this file gives each kind of tool a row
// of its own, and adds the Tasks panel above the composer.
//
//   command      the command, its description or working directory, Running
//                with a timer, Failed or Stopped, its exit code when the
//                harness reports one, and stdout then stderr in an output
//                box; a background one reads "Running in background" until
//                its task ends, then how it ended (agent-background.js)
//   file_change  "Edited path +N −M" (Created, Deleted, Moved), expanding to a
//                unified diff
//   web          a web search (the query and its links), a fetched or opened
//                page (URL, prompt), a search in a page
//   file_read    reads and searches (Read, Grep, Glob, LS, Codex's
//                view_image, OpenCode's read, glob and grep): one line,
//                expanding to the result
//   mcp          an MCP or dynamic tool: "server · tool", its arguments as
//                JSON and its result
//   todo         Claude's TodoWrite and task tools: one line, no body; the
//                list itself is the Tasks panel, never a timeline row
//
// Any other tool keeps the generic row. Subagent launches (#1629) and
// questions (#1630) aren't typed here.
//
// Renderers register by kind: `agentToolRenderers[kind] = { summary(item,
// ctx) → parts, body(item, ctx) → Node | null }`. The timeline's `tool` (a
// call in place) and `call` (a call inside an open group) rows draw through
// them. `agentDiffNode(diff, ctx)` draws a diff for anyone who has one (the
// approval card, #1630).
//
// Tool data never goes through innerHTML: every string is set as text.

// ---------------------------------------------------------------------------
// Kinds and readers (crow#1873)
// ---------------------------------------------------------------------------
//
// A call's row is chosen by its `tool_kind`, which every harness sets
// (crow#1868). `search` draws as a `file_read` row; `task`, `question` and
// `other` keep the generic row (subagents and questions have rows of their
// own), except Claude's task-list tools.
//
// Each harness names its tools and shapes their input its own way, so a
// reader per harness says which of its calls it draws and reads them into
// what the rows show:
//
//   kindOf(item)          the kind of a call stored without `tool_kind`
//   accepts(item, row)    whether the call draws as that row
//   command(item)         { command, description, cwd, exitCode }
//   backgroundLaunch(item) whether the call's own data says it went to the
//                         background (agent-background.js)
//   web(item)             { mode: search | fetch | open | find, query, url,
//                         prompt, pattern }
//   fileRead(item)        { mode: read | view | grep | glob | list | search,
//                         path, pattern, offset, limit }
//   changeKind(item)      write | create | update | delete
//   inputHunks(item, input, hasResult)  the diff its input describes, when
//                         the result has none: hunks, 'unavailable' or null
//   mcpName(item)         { server, tool }; `server` null for a bare tool
//   noDiff(item)          why a change that was made has no diff to show
//
// Claude's reader knows its tools by name, so its rows read as they did
// before crow#1873, and a call stored without `tool_kind` takes its name's
// kind (runtime-events.mjs toolKind). Codex's reads the items its runner
// maps from `codex app-server` (codex-events.mjs), and OpenCode's the calls
// its runner maps from OpenCode's server (opencode-events.mjs). Grok Build
// and Antigravity, whose calls come over ACP already in the contract's fields
// (acp-events.mjs, crow#2042, crow#2044), and a harness this build doesn't know get the generic reader:
// those fields, by kind.

// The row each contract kind draws as.
const AGENT_ROW_KINDS = {
  command: 'command', file_change: 'file_change', file_read: 'file_read', search: 'file_read', web: 'web', mcp: 'mcp',
};

// Claude's tools that have a typed row, by that row.
const AGENT_CLAUDE_ROWS = {
  Bash: 'command',
  Edit: 'file_change', MultiEdit: 'file_change', Write: 'file_change', NotebookEdit: 'file_change',
  WebSearch: 'web', WebFetch: 'web',
  Read: 'file_read', Grep: 'file_read', Glob: 'file_read', LS: 'file_read',
  TodoWrite: 'todo', TaskCreate: 'todo', TaskUpdate: 'todo', TaskList: 'todo', TaskGet: 'todo',
};

// `{server, tool}` for `mcp__<server>__<tool>`, else null.
function agentMcpName(name) {
  if (typeof name !== 'string' || !name.startsWith('mcp__')) return null;
  const parts = name.slice(5).split('__');
  if (parts.length < 2 || !parts[0] || !parts.slice(1).join('__')) return null;
  return { server: parts[0], tool: parts.slice(1).join('__') };
}

// Claude's kind for a tool name (runtime-events.mjs toolKind), for a call
// stored without `tool_kind`.
function agentClaudeToolKind(name) {
  if (typeof name !== 'string') return 'other';
  if (name.startsWith('mcp__')) return 'mcp';
  switch (name) {
    case 'Bash': case 'BashOutput': case 'KillShell': case 'KillBash': case 'PowerShell': return 'command';
    case 'Read': case 'NotebookRead': return 'file_read';
    case 'Edit': case 'Write': case 'MultiEdit': case 'NotebookEdit': return 'file_change';
    case 'Grep': case 'Glob': case 'LS': return 'search';
    case 'WebFetch': case 'WebSearch': return 'web';
    case 'Task': case 'Agent': return 'task';
    case 'AskUserQuestion': return 'question';
    default: return 'other';
  }
}

// A command's exit code, when its result carries one (Codex's do).
function agentExitCode(item) {
  const r = item && item.result;
  return r && r.type === 'command' && Number.isInteger(r.exit_code) ? r.exit_code : null;
}

// The generic reader: the contract's own fields, by kind.
const agentGenericToolReader = {
  name: 'generic',
  kindOf() { return 'other'; },
  accepts(item, row) { return row !== 'todo'; },
  command(item) {
    const input = agentInput(item);
    return { command: agentStr(input.command), description: '', cwd: agentStr(input.cwd), exitCode: agentExitCode(item) };
  },
  backgroundLaunch() { return false; },
  web(item) {
    const input = agentInput(item);
    const url = agentStr(input.url);
    if (!url || agentStr(input.query)) return { mode: 'search', query: agentStr(input.query) };
    if (agentStr(input.pattern)) return { mode: 'find', url, pattern: agentStr(input.pattern) };
    return { mode: 'open', url };
  },
  fileRead(item) {
    const input = agentInput(item);
    const path = input.file_path || input.path;
    if (item.tool_kind === 'search') {
      return { mode: 'search', path, pattern: agentStr(input.pattern) || agentStr(input.query) };
    }
    return { mode: 'read', path };
  },
  changeKind(item) {
    const kind = agentInput(item).kind;
    return kind === 'add' ? 'create' : kind === 'delete' ? 'delete' : 'update';
  },
  inputHunks() { return null; },
  noDiff() { return 'No diff: the file was too large to diff, or the diff timed out.'; },
  mcpName(item) {
    const name = agentStr(item && item.tool_name);
    return agentMcpName(name) || { server: 'mcp', tool: name };
  },
};

// Claude Code's tools, by name.
const agentClaudeToolReader = Object.assign({}, agentGenericToolReader, {
  name: 'claude',
  kindOf(item) { return agentClaudeToolKind(item.tool_name); },
  accepts(item, row) {
    const name = item.tool_name || '';
    if (row === 'mcp') return !!agentMcpName(name);
    return AGENT_CLAUDE_ROWS[name] === row;
  },
  command(item) {
    const input = agentInput(item);
    return { command: agentStr(input.command), description: agentStr(input.description).trim(), cwd: '',
      exitCode: agentExitCode(item) };
  },
  // Bash's `run_in_background`, or a launch Claude Code answered while the
  // command still runs (its placeholder is the output).
  backgroundLaunch(item) {
    return agentInput(item).run_in_background === true
      || (item.status === 'running' && typeof item.output_text === 'string' && item.output_text !== '');
  },
  web(item) {
    const input = agentInput(item);
    if (item.tool_name === 'WebFetch') return { mode: 'fetch', url: agentStr(input.url), prompt: agentStr(input.prompt) };
    return { mode: 'search', query: agentStr(input.query) };
  },
  fileRead(item) {
    const input = agentInput(item);
    const path = input.file_path || input.path;
    switch (item.tool_name) {
      case 'Read': return { mode: 'read', path, offset: input.offset, limit: input.limit };
      case 'Grep': return { mode: 'grep', path, pattern: agentStr(input.pattern) };
      case 'Glob': return { mode: 'glob', path, pattern: agentStr(input.pattern) };
      default: return { mode: 'list', path };
    }
  },
  changeKind(item) { return item.tool_name === 'Write' ? 'write' : 'update'; },
  // Edit's strings, MultiEdit's edits, Write's content and NotebookEdit's
  // cell, for a call whose result has no hunks (declined, failed, or a
  // runner that reports none).
  inputHunks(item, input, hasResult) {
    switch (item.tool_name) {
      case 'Edit':
        // The result's hunks, when it has some, place the edit in the file;
        // else its strings are the change.
        if (typeof input.old_string !== 'string' && typeof input.new_string !== 'string') {
          return hasResult ? 'unavailable' : null;
        }
        return [agentComputedHunk(input.old_string, input.new_string, 'edit')];
      case 'MultiEdit': {
        const edits = Array.isArray(input.edits) ? input.edits.filter((e) => e && typeof e === 'object') : [];
        if (!edits.length) return hasResult ? 'unavailable' : null;
        return edits.map((e, i) => agentComputedHunk(e.old_string, e.new_string,
          edits.length > 1 ? 'edit ' + (i + 1) + ' of ' + edits.length : 'edit'));
      }
      case 'Write':
        // A result means the file existed and its old text isn't known: the
        // content alone isn't the change.
        if (hasResult) return 'unavailable';
        if (typeof input.content !== 'string') return null;
        return [agentComputedHunk('', input.content, 'content')];
      case 'NotebookEdit':
        if (typeof input.new_source !== 'string') return null;
        return [agentComputedHunk('', input.edit_mode === 'delete' ? '' : input.new_source, 'cell')];
      default:
        return null;
    }
  },
});

// Codex, as its runner maps app-server's items (codex-events.mjs): `shell`
// with its working directory and exit code, `apply_patch` one file per call
// with the diff in its result, `web_search` (a search, an opened page, a
// search in a page), `view_image`, and MCP tools as `mcp__server__tool` or
// dynamic tools as `namespace__tool`.
const agentCodexToolReader = Object.assign({}, agentGenericToolReader, {
  name: 'codex',
  fileRead(item) {
    if (item.tool_name === 'view_image') return { mode: 'view', path: agentInput(item).file_path };
    return agentGenericToolReader.fileRead(item);
  },
  mcpName(item) {
    const name = agentStr(item && item.tool_name);
    const mcp = agentMcpName(name);
    if (mcp) return mcp;
    const at = name.indexOf('__');
    return at > 0 && at + 2 < name.length ? { server: name.slice(0, at), tool: name.slice(at + 2) } : { server: null, tool: name };
  },
});

// OpenCode, as its runner maps its server's calls (opencode-events.mjs,
// crow#2037): `shell` with its exit code, `read` with its lines, `glob` and
// `grep`, `edit` and `write` with the edit in their input, `patch` one file
// per call with the diff in its result, `webfetch`, `websearch`, and MCP tools
// as `mcp__server__tool`.
const agentOpencodeToolReader = Object.assign({}, agentGenericToolReader, {
  name: 'opencode',
  // A shell call that asked for the background. It has no launch placeholder:
  // its output is the command's own.
  backgroundLaunch(item) { return agentInput(item).background === true; },
  fileRead(item) {
    const input = agentInput(item);
    const path = input.file_path || input.path;
    switch (item.tool_name) {
      case 'read': return { mode: 'read', path, offset: input.offset, limit: input.limit };
      case 'glob': case 'grep': return { mode: item.tool_name, path, pattern: agentStr(input.pattern) };
      default: return agentGenericToolReader.fileRead(item);
    }
  },
  // Until it is approved or done, `write` doesn't say whether the file is new.
  changeKind(item) {
    const kind = agentGenericToolReader.changeKind(item);
    return kind === 'update' && item.tool_name === 'write' ? 'write' : kind;
  },
  // The edit a call asked for, when its result has no diff: declined, failed
  // or still waiting.
  inputHunks(item, input, hasResult) {
    if (hasResult) return 'unavailable';
    if (item.tool_name === 'edit' && (typeof input.old_string === 'string' || typeof input.new_string === 'string')) {
      return [agentComputedHunk(input.old_string, input.new_string, 'edit')];
    }
    if (item.tool_name === 'write' && typeof input.content === 'string') {
      return [agentComputedHunk('', input.content, 'content')];
    }
    return null;
  },
  noDiff(item) {
    return item.tool_name === 'write' ? 'No diff: OpenCode reports none when it writes over a file.'
      : agentGenericToolReader.noDiff(item);
  },
});

const AGENT_TOOL_READERS = {
  claude: agentClaudeToolReader, codex: agentCodexToolReader, opencode: agentOpencodeToolReader,
};

// The open view's harness, else null.
function agentCurrentHarness() {
  return typeof agentView !== 'undefined' && agentView && agentView.harness ? agentView.harness : null;
}

// The reader for `harness` (the open view's when left out). A session whose
// harness isn't known yet is Claude's, as every session was before
// crow#1868; one this build doesn't know gets the generic reader.
function agentToolReader(harness) {
  const h = harness === undefined ? agentCurrentHarness() : harness;
  if (!h) return agentClaudeToolReader;
  return AGENT_TOOL_READERS[h] || agentGenericToolReader;
}

// The kind of row a tool call draws as, or null for the generic row.
// `harness` as for agentToolReader.
function agentTypedToolKind(item, harness) {
  if (!item || item.kind !== 'tool_call') return null;
  const reader = agentToolReader(harness);
  const kind = typeof item.tool_kind === 'string' && item.tool_kind ? item.tool_kind : reader.kindOf(item);
  const row = AGENT_ROW_KINDS[kind] || (kind === 'other' ? 'todo' : null);
  return row && reader.accepts(item, row) ? row : null;
}

// agent-timeline.js's state, plus `stopped` for a command its result says was
// interrupted.
function agentTypedState(item) {
  const state = agentToolState(item);
  if (state === 'done' && item.result && item.result.type === 'command' && item.result.interrupted === true) return 'stopped';
  return state;
}

function agentStr(v) { return typeof v === 'string' ? v : ''; }

// `path` relative to the session's worktree, when it is inside it.
function agentRelPath(path, root) {
  const p = agentStr(path);
  const r = agentStr(root).replace(/\/+$/, '');
  if (!p || !r) return p;
  if (p === r) return '.';
  return p.startsWith(r + '/') ? p.slice(r.length + 1) : p;
}

function agentCount(n) { return String(n).replace(/\B(?=(\d{3})+(?!\d))/g, ','); }

// ---------------------------------------------------------------------------
// Output text: ANSI escapes stripped, carriage-return redraws collapsed
// ---------------------------------------------------------------------------

const AGENT_ESC = String.fromCharCode(27);
const AGENT_CSI8 = String.fromCharCode(155);
const AGENT_BEL = String.fromCharCode(7);
// CSI sequences (colors, cursor moves), OSC sequences (titles, links) and the
// other two-byte escapes.
const AGENT_ANSI = new RegExp([
  '(?:' + AGENT_ESC + '\\[|' + AGENT_CSI8 + ')[0-?]*[ -/]*[@-~]',
  AGENT_ESC + '\\][^' + AGENT_BEL + AGENT_ESC + ']*(?:' + AGENT_BEL + '|' + AGENT_ESC + '\\\\)?',
  AGENT_ESC + '[ -/]*[0-~]',
].join('|'), 'g');

function agentStripAnsi(text) {
  return agentStr(text).replace(AGENT_ANSI, '');
}

// Text for an output box: no escapes, CRLF as LF, and a line a progress bar
// redrew with `\r` as what it showed last.
function agentCleanOutput(text) {
  return agentStripAnsi(text).replace(/\r\n/g, '\n').split('\n')
    .map((line) => (line.includes('\r') ? line.slice(line.lastIndexOf('\r') + 1) : line))
    .join('\n');
}

// A command's output: stdout then stderr from its structured result, with a
// newline between them when stdout doesn't end in one; else its result text.
function agentCommandOutput(item) {
  const r = item && item.result;
  if (r && r.type === 'command' && (typeof r.stdout === 'string' || typeof r.stderr === 'string')) {
    const out = agentStr(r.stdout);
    const err = agentStr(r.stderr);
    if (out || err) return out && err && !out.endsWith('\n') ? out + '\n' + err : out + err;
  }
  return agentStr(item && item.output_text);
}

// ---------------------------------------------------------------------------
// Diffs
// ---------------------------------------------------------------------------

// Lines of a text; a final newline ends the last line, it doesn't start one.
function agentLines(text) {
  const s = agentStr(text);
  if (!s) return [];
  const lines = s.split('\n');
  if (s.endsWith('\n')) lines.pop();
  return lines;
}

// Line diff of `a` → `b` as [sign, text] ops (' ', '-' or '+'), removals
// before additions in each change. A longest-common-subsequence table, which
// is plenty for an edit's strings; past a million cells it gives up and
// replaces the middle whole.
const AGENT_DIFF_CELLS = 1000000;
function agentDiffLines(a, b) {
  let start = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) start += 1;
  let endA = a.length;
  let endB = b.length;
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) { endA -= 1; endB -= 1; }
  const ops = a.slice(0, start).map((t) => [' ', t]);
  const x = a.slice(start, endA);
  const y = b.slice(start, endB);
  const n = x.length;
  const m = y.length;
  if ((n + 1) * (m + 1) > AGENT_DIFF_CELLS) {
    x.forEach((t) => ops.push(['-', t]));
    y.forEach((t) => ops.push(['+', t]));
  } else {
    // lcs[i * (m + 1) + j]: the LCS of x[i..] and y[j..].
    const w = m + 1;
    const lcs = new Uint32Array((n + 1) * w);
    for (let i = n - 1; i >= 0; i--) {
      for (let j = m - 1; j >= 0; j--) {
        lcs[i * w + j] = x[i] === y[j] ? lcs[(i + 1) * w + j + 1] + 1
          : Math.max(lcs[(i + 1) * w + j], lcs[i * w + j + 1]);
      }
    }
    let i = 0;
    let j = 0;
    while (i < n || j < m) {
      if (i < n && j < m && x[i] === y[j]) { ops.push([' ', x[i]]); i += 1; j += 1; }
      else if (j >= m || (i < n && lcs[(i + 1) * w + j] >= lcs[i * w + j + 1])) { ops.push(['-', x[i]]); i += 1; }
      else { ops.push(['+', y[j]]); j += 1; }
    }
  }
  for (let k = endA; k < a.length; k++) ops.push([' ', a[k]]);
  return ops;
}

// A hunk from text the browser diffed itself. Where it sits in the file isn't
// known, so it has no line numbers.
function agentComputedHunk(before, after, label) {
  return { label, numbered: false, lines: agentDiffLines(agentLines(before), agentLines(after)).map(([s, t]) => s + t) };
}

function agentResultHunk(h) {
  return {
    numbered: true, oldStart: h.old_start, oldLines: h.old_lines, newStart: h.new_start, newLines: h.new_lines,
    lines: Array.isArray(h.lines) ? h.lines.filter((l) => typeof l === 'string') : [],
  };
}

// item → Map(reader → its diff): the same item reads differently by harness
// (an item the Inbox draws for one session, the view for another).
const agentDiffCache = new WeakMap();

// A file change's diff: { path, change: create | update | write | delete,
// movedFrom, hunks, added, removed, from: result | input, cut, held,
// unavailable }. From the structured result when the call has one; else
// worked out here from the input, as the harness's reader reads it (a
// declined or failed call, a harness that reports none, or a result whose
// hunks don't describe the change). `held`: the change was held for review
// instead of written, so the hunks are a proposal. `unavailable`: there is no
// diff to show (an update whose old text isn't known). `movedFrom`: the path
// a moved file had (Codex). null when there's nothing to show. `harness` as
// for agentToolReader.
function agentFileDiff(item, harness) {
  if (!item || typeof item !== 'object') return null;
  const reader = agentToolReader(harness);
  let byReader = agentDiffCache.get(item);
  if (!byReader) {
    byReader = new Map();
    agentDiffCache.set(item, byReader);
  }
  if (byReader.has(reader)) return byReader.get(reader);
  const diff = agentBuildFileDiff(item, reader);
  byReader.set(reader, diff);
  return diff;
}

function agentBuildFileDiff(item, reader) {
  const input = agentInput(item);
  const r = item.result && typeof item.result === 'object' ? item.result : null;
  const fileResult = r && r.type === 'file_change' && Array.isArray(r.hunks) ? r : null;
  let path = agentStr(input.file_path) || agentStr(input.notebook_path);
  let change = reader.changeKind(item);
  const movedFrom = agentStr(input.moved_from) || null;
  const held = !!fileResult && fileResult.staged === true;
  if (fileResult) {
    path = agentStr(fileResult.file_path) || path;
    // A deletion's result is an update that removes every line.
    if (change !== 'delete') change = fileResult.change === 'create' ? 'create' : 'update';
  }
  // No diff to show, though the result says the file changed.
  const unavailable = () => ({ path, change, movedFrom, hunks: [], added: 0, removed: 0, from: 'result', cut: false,
    held, unavailable: true });
  let hunks = null;
  let from = 'input';
  if (fileResult && fileResult.diff_unavailable !== true) {
    from = 'result';
    hunks = fileResult.hunks.filter((h) => h && typeof h === 'object').map(agentResultHunk);
    // A created file's text is the input's content: a patch from /dev/null.
    if (!hunks.length && change === 'create' && typeof input.content === 'string') {
      const lines = agentLines(input.content);
      hunks = [{ numbered: true, oldStart: 0, oldLines: 0, newStart: lines.length ? 1 : 0, newLines: lines.length,
        lines: lines.map((l) => '+' + l) }];
    }
  } else if (r && r.type === 'notebook_edit') {
    from = 'result';
    path = agentStr(r.file_path) || path;
    const after = input.edit_mode === 'delete' || r.edit_mode === 'delete' ? '' : agentStr(r.new_source);
    hunks = [agentComputedHunk(agentStr(r.old_source), after, 'cell')];
  } else if (item.input_truncated) {
    // Cut strings aren't the whole edit: diffing them would invent a change.
    return { path, change, movedFrom, hunks: [], added: 0, removed: 0, from, cut: true, held, unavailable: false };
  } else {
    const own = reader.inputHunks(item, input, !!fileResult);
    if (own === 'unavailable') return unavailable();
    // A harness whose diff is its result alone: one that isn't diffable.
    if (!Array.isArray(own)) return fileResult ? unavailable() : null;
    hunks = own;
  }
  let added = 0;
  let removed = 0;
  for (const h of hunks) {
    for (const l of h.lines) {
      if (l[0] === '+') added += 1;
      else if (l[0] === '-') removed += 1;
    }
  }
  return { path, change, movedFrom, hunks, added, removed, from,
    cut: from === 'result' && item.result_truncated === true, held, unavailable: false };
}

// "+3 −1" (only the sides that aren't zero, or "+0" when both are).
function agentDiffStatNode(added, removed) {
  const node = el('span', 'agent-diffstat');
  if (added || !removed) node.appendChild(el('span', 'agent-diffstat-add', '+' + agentCount(added)));
  if (added && removed) node.appendChild(document.createTextNode(' '));
  if (removed) node.appendChild(el('span', 'agent-diffstat-del', '−' + agentCount(removed)));
  return node;
}

const AGENT_DIFF_LINES = 400;

// A unified diff in a box that scrolls both ways: hunk headers, old and new
// line numbers, and added, removed and context lines. Past 400 lines it
// shows the first 400 and a "Show all N lines" button.
function agentDiffNode(diff, ctx) {
  const box = el('div', 'agent-diff');
  const body = el('div', 'agent-diff-body');
  box.appendChild(body);
  const hunks = (diff && diff.hunks) || [];
  const total = hunks.reduce((n, h) => n + h.lines.length, 0);
  let widest = 1;
  for (const h of hunks) {
    if (h.numbered) widest = Math.max(widest, String((h.oldStart || 0) + (h.oldLines || 0)).length, String((h.newStart || 0) + (h.newLines || 0)).length);
  }
  box.style.setProperty('--agent-ln', (widest + 1) + 'ch');
  const allKey = ctx && ctx.key ? ctx.key + '#all' : null;
  const draw = (limit) => {
    body.textContent = '';
    let shown = 0;
    for (const h of hunks) {
      if (shown >= limit) break;
      const header = h.numbered
        ? '@@ -' + h.oldStart + ',' + h.oldLines + ' +' + h.newStart + ',' + h.newLines + ' @@'
        : '@@ ' + (h.label || 'edit') + ' @@';
      body.appendChild(el('div', 'agent-diff-hunk', header));
      let oldNo = h.oldStart;
      let newNo = h.newStart;
      for (const line of h.lines) {
        if (shown >= limit) break;
        shown += 1;
        const sign = line[0];
        const kind = sign === '+' ? 'add' : sign === '-' ? 'del' : sign === '\\' ? 'meta' : 'ctx';
        const row = el('div', 'agent-diff-line ' + kind);
        let o = '';
        let n = '';
        if (h.numbered && kind !== 'meta') {
          if (kind !== 'add') o = String(oldNo++);
          if (kind !== 'del') n = String(newNo++);
        }
        row.appendChild(el('span', 'agent-diff-ln', o));
        row.appendChild(el('span', 'agent-diff-ln', n));
        row.appendChild(el('span', 'agent-diff-sign', kind === 'meta' ? '' : kind === 'ctx' ? ' ' : sign));
        row.appendChild(el('span', 'agent-diff-text', kind === 'ctx' && sign !== ' ' ? line : line.slice(1)));
        body.appendChild(row);
      }
    }
  };
  const showAll = !!(allKey && ctx.isOpen && ctx.isOpen(allKey));
  if (total <= AGENT_DIFF_LINES || showAll) {
    draw(Infinity);
    return box;
  }
  draw(AGENT_DIFF_LINES);
  // "Show all" draws this diff's own lines: another diff is another node.
  const wrap = domMorphMark(el('div', 'agent-diff-wrap'), 'replace', JSON.stringify(hunks));
  wrap.appendChild(box);
  const more = el('button', 'agent-show-all', 'Show all ' + agentCount(total) + ' lines');
  more.type = 'button';
  more.addEventListener('click', () => {
    draw(Infinity);
    more.remove();
    if (allKey && ctx.setOpen) ctx.setOpen(allKey, true);
  });
  wrap.appendChild(more);
  return wrap;
}

// ---------------------------------------------------------------------------
// Output boxes
// ---------------------------------------------------------------------------

const AGENT_OUTPUT_LINES = 200;
const AGENT_OUTPUT_CHARS = 20000;

// Text in a box capped at 20rem that scrolls both ways. Past 200 lines (or
// 20,000 characters) it shows the start and a "Show all" button.
function agentOutputNode(text, ctx, opts) {
  const o = opts || {};
  const clean = agentCleanOutput(text);
  // "Show all" shows this text: other text is another node.
  const wrap = domMorphMark(el('div', 'agent-output-wrap'), 'replace', clean);
  const pre = el('pre', 'agent-output' + (o.error ? ' error' : ''));
  wrap.appendChild(pre);
  const lines = clean.split('\n');
  const allKey = ctx && ctx.key ? ctx.key + (o.part ? '#' + o.part : '') + '#all' : null;
  const long = lines.length > AGENT_OUTPUT_LINES || clean.length > AGENT_OUTPUT_CHARS;
  if (!long || (allKey && ctx.isOpen && ctx.isOpen(allKey))) {
    pre.textContent = clean;
  } else {
    pre.textContent = lines.slice(0, AGENT_OUTPUT_LINES).join('\n').slice(0, AGENT_OUTPUT_CHARS);
    const label = lines.length > AGENT_OUTPUT_LINES ? 'Show all ' + agentCount(lines.length) + ' lines' : 'Show all';
    const more = el('button', 'agent-show-all', label);
    more.type = 'button';
    more.addEventListener('click', () => {
      pre.textContent = clean;
      more.remove();
      if (allKey && ctx.setOpen) ctx.setOpen(allKey, true);
    });
    wrap.appendChild(more);
  }
  if (o.truncated) wrap.appendChild(el('div', 'agent-call-note', 'Output cut short'));
  return wrap;
}

// ---------------------------------------------------------------------------
// Links
// ---------------------------------------------------------------------------

// Only http(s) URLs become links, the check session-header.js uses.
function agentSafeHref(url) {
  const s = agentStr(url).trim();
  return /^https?:\/\//i.test(s) ? s : null;
}

function agentLinkNode(text, url) {
  const href = agentSafeHref(url);
  if (!href) return el('span', 'agent-link-text', text || agentStr(url));
  const a = el('a', 'agent-link', text || href);
  a.href = href;
  a.target = '_blank';
  a.rel = 'noopener noreferrer';
  return a;
}

// WebSearch's links: from its structured result, else from the "Links: [...]"
// line of its result text.
function agentSearchLinks(item) {
  const r = item && item.result;
  let links = r && r.type === 'web_search' && Array.isArray(r.links) ? r.links : null;
  if (!links) {
    const m = /^Links: (\[.*\])$/m.exec(agentStr(item && item.output_text));
    if (m) {
      try { links = JSON.parse(m[1]); } catch (_) { links = null; }
    }
  }
  return (Array.isArray(links) ? links : [])
    .filter((l) => l && typeof l === 'object' && typeof l.url === 'string')
    .map((l) => ({ title: agentStr(l.title), url: l.url }));
}

// ---------------------------------------------------------------------------
// Renderers by kind
// ---------------------------------------------------------------------------
//
// summary(item, ctx) returns the header's parts, in order: a string (the
// first is the row's label), { code } for a path, command or pattern,
// { muted } for a note, or a Node.

const agentToolRenderers = {};

// The verb for a state: present while it runs, past once done, base when it
// failed, was declined or stopped (its chip says which).
function agentVerb(item, present, past, base) {
  const state = agentTypedState(item);
  return state === 'in_progress' ? present : state === 'done' ? past : base;
}

// The harness a row is drawn for: the timeline's context says (agent-view.js
// agentRenderCtx), else it is the open view's.
function agentCtxHarness(ctx) {
  return ctx && ctx.harness !== undefined ? ctx.harness : undefined;
}

function agentCtxReader(ctx) { return agentToolReader(agentCtxHarness(ctx)); }

// "Name value" lines above a row's output: [name, string | Node] pairs.
function agentFieldsNode(fields) {
  const meta = el('div', 'agent-tool-fields');
  for (const [name, value] of fields) {
    const field = el('div', 'agent-tool-field');
    field.appendChild(el('span', 'agent-tool-field-name', name));
    field.appendChild(typeof value === 'string' ? el('span', 'agent-tool-field-value', value) : value);
    meta.appendChild(field);
  }
  return meta;
}

// Whether a command's output comes from its result's two streams, not its
// output text (agentCommandOutput).
function agentCommandHasStreams(item) {
  const r = item && item.result;
  return !!r && r.type === 'command' && (typeof r.stdout === 'string' || typeof r.stderr === 'string');
}

agentToolRenderers.command = {
  summary(item, ctx) {
    const cmd = agentCtxReader(ctx).command(item);
    const first = cmd.command.split('\n').map((l) => l.trim()).find(Boolean) || 'a command';
    const parts = [{ code: first }];
    if (cmd.description) parts.push({ muted: cmd.description });
    return parts;
  },
  body(item, ctx) {
    const frag = document.createDocumentFragment();
    const cmd = agentCtxReader(ctx).command(item);
    if (cmd.command) frag.appendChild(el('pre', 'agent-cmd', cmd.command));
    // Where it ran and how it exited, when the harness says (Codex).
    const fields = [];
    if (cmd.cwd) fields.push(['Directory', cmd.cwd]);
    if (cmd.exitCode != null) fields.push(['Exit code', String(cmd.exitCode)]);
    if (fields.length) frag.appendChild(agentFieldsNode(fields));
    // Sent to the background (crow#1698): a note while its task runs, then
    // how it ended, never Claude Code's launch placeholder.
    const bg = typeof agentBackgroundCommand === 'function' ? agentBackgroundCommand(item, agentCtxHarness(ctx)) : null;
    if (bg) {
      frag.appendChild(agentBackgroundCommandBody(bg, ctx));
      return frag;
    }
    const state = agentTypedState(item);
    const output = agentCommandOutput(item);
    if (state === 'in_progress') {
      // A harness that streams a running command's output (Codex) shows it
      // as it comes.
      if (output) frag.appendChild(agentOutputNode(output, ctx, { truncated: item.output_truncated === true }));
      return frag;
    }
    if (output) {
      frag.appendChild(agentOutputNode(output, ctx, {
        error: state === 'failed',
        truncated: agentCommandHasStreams(item) ? item.result_truncated === true : item.output_truncated === true,
      }));
    } else {
      frag.appendChild(el('div', 'agent-call-note', 'No output'));
    }
    return frag;
  },
};

const AGENT_CHANGE_VERBS = {
  create: ['Creating', 'Created', 'Create'],
  write: ['Writing', 'Wrote', 'Write'],
  delete: ['Deleting', 'Deleted', 'Delete'],
  move: ['Moving', 'Moved', 'Move'],
  update: ['Editing', 'Edited', 'Edit'],
};

agentToolRenderers.file_change = {
  summary(item, ctx) {
    const diff = agentFileDiff(item, agentCtxHarness(ctx));
    const input = agentInput(item);
    const root = ctx && ctx.root;
    const path = (diff && diff.path) || agentStr(input.file_path) || agentStr(input.notebook_path);
    const verbs = AGENT_CHANGE_VERBS[diff && diff.movedFrom ? 'move' : diff && diff.change] || AGENT_CHANGE_VERBS.update;
    // A held change wasn't made: the base verb, and the chip says why.
    const verb = diff && diff.held ? verbs[2] : agentVerb(item, verbs[0], verbs[1], verbs[2]);
    const parts = [verb];
    if (diff && diff.movedFrom) parts.push({ code: agentRelPath(diff.movedFrom, root) }, 'to');
    parts.push({ code: agentRelPath(path, root) || 'a file' });
    if (diff && !diff.cut && !diff.held && !diff.unavailable && agentTypedState(item) === 'done') {
      parts.push(agentDiffStatNode(diff.added, diff.removed));
    }
    return parts;
  },
  body(item, ctx) {
    const frag = document.createDocumentFragment();
    const diff = agentFileDiff(item, agentCtxHarness(ctx));
    const state = agentTypedState(item);
    if (state !== 'done' && state !== 'in_progress' && item.output_text) {
      frag.appendChild(agentOutputNode(item.output_text, ctx, { error: state === 'failed', part: 'error' }));
    }
    if (diff && diff.unavailable) {
      frag.appendChild(el('div', 'agent-call-note', diff.held ? 'Held for review: the file is unchanged.'
        : agentCtxReader(ctx).noDiff(item)));
    } else if (diff && diff.cut && !diff.hunks.length) {
      frag.appendChild(el('div', 'agent-call-note', 'The change was too large to keep whole, so there is no diff.'));
    } else if (diff && diff.hunks.length) {
      if (diff.held) frag.appendChild(el('div', 'agent-call-note', 'Proposed change. The file is unchanged.'));
      else if (diff.from === 'input' && state !== 'done') frag.appendChild(el('div', 'agent-call-note', 'Proposed change'));
      frag.appendChild(agentDiffNode(diff, ctx));
      if (diff.cut) frag.appendChild(el('div', 'agent-call-note', 'Diff cut short'));
    } else if (state === 'done') {
      frag.appendChild(el('div', 'agent-call-note', diff && diff.held ? 'Held for review: the file is unchanged.' : 'No changes'));
    }
    return frag;
  },
};

function agentUrlHost(url) {
  try { return new URL(agentStr(url)).host; } catch (_) { return ''; }
}

// A web call's verbs by mode: a fetched page (Claude's WebFetch), an opened
// one, or a search in one (Codex).
const AGENT_WEB_VERBS = {
  fetch: ['Fetching', 'Fetched', 'Fetch'],
  open: ['Opening', 'Opened', 'Open'],
  find: ['Searching', 'Searched', 'Search'],
};

agentToolRenderers.web = {
  summary(item, ctx) {
    const web = agentCtxReader(ctx).web(item);
    if (web.mode === 'find') {
      const verbs = AGENT_WEB_VERBS.find;
      return [agentVerb(item, verbs[0], verbs[1], verbs[2]), { code: web.pattern || '…' }, 'in',
        { code: agentUrlHost(web.url) || web.url || 'a page' }];
    }
    if (AGENT_WEB_VERBS[web.mode]) {
      const verbs = AGENT_WEB_VERBS[web.mode];
      return [agentVerb(item, verbs[0], verbs[1], verbs[2]), { code: agentUrlHost(web.url) || web.url || 'a page' }];
    }
    const parts = [agentVerb(item, 'Searching the web', 'Searched the web', 'Search the web')];
    const query = agentStr(web.query).trim();
    if (query) parts.push({ code: query });
    return parts;
  },
  body(item, ctx) {
    const frag = document.createDocumentFragment();
    const web = agentCtxReader(ctx).web(item);
    const state = agentTypedState(item);
    if (AGENT_WEB_VERBS[web.mode]) {
      const fields = [['URL', agentLinkNode(web.url, web.url)]];
      if (web.prompt) fields.push(['Prompt', web.prompt]);
      if (web.pattern) fields.push(['Pattern', web.pattern]);
      frag.appendChild(agentFieldsNode(fields));
      if (state !== 'in_progress' && item.output_text) {
        frag.appendChild(agentOutputNode(item.output_text, ctx, { error: state === 'failed', truncated: item.output_truncated === true }));
      }
      return frag;
    }
    const links = agentSearchLinks(item);
    if (links.length) {
      const list = el('ul', 'agent-links');
      for (const l of links) {
        const li = el('li', 'agent-links-item');
        li.appendChild(agentLinkNode(l.title, l.url));
        li.appendChild(el('span', 'agent-link-url', l.url));
        list.appendChild(li);
      }
      frag.appendChild(list);
    } else if (state !== 'in_progress' && item.output_text) {
      frag.appendChild(agentOutputNode(item.output_text, ctx, { error: state === 'failed', truncated: item.output_truncated === true }));
    }
    return frag;
  },
};

agentToolRenderers.file_read = {
  summary(item, ctx) {
    const read = agentCtxReader(ctx).fileRead(item);
    const path = agentRelPath(read.path, ctx && ctx.root);
    switch (read.mode) {
      case 'read': {
        const parts = [agentVerb(item, 'Reading', 'Read', 'Read'), { code: path || 'a file' }];
        const from = Number(read.offset);
        const count = Number(read.limit);
        if (from > 0 && count > 0) parts.push({ muted: '· lines ' + from + '–' + (from + count - 1) });
        else if (from > 0) parts.push({ muted: '· from line ' + from });
        else if (count > 0) parts.push({ muted: '· first ' + count + ' lines' });
        return parts;
      }
      case 'view':
        return [agentVerb(item, 'Viewing', 'Viewed', 'View'), { code: path || 'an image' }];
      case 'grep': case 'glob': case 'search': {
        if (read.mode === 'search' && !read.pattern) {
          const parts = [agentVerb(item, 'Searching', 'Searched', 'Search')];
          if (path) parts.push({ code: path });
          return parts;
        }
        const parts = [read.mode === 'glob'
          ? agentVerb(item, 'Finding files matching', 'Found files matching', 'Find files matching')
          : agentVerb(item, 'Searching for', 'Searched for', 'Search for'),
        { code: agentStr(read.pattern) || '…' }];
        if (path) parts.push('in', { code: path });
        return parts;
      }
      default:
        return [agentVerb(item, 'Listing', 'Listed', 'List'), { code: path || '.' }];
    }
  },
  body(item, ctx) {
    const state = agentTypedState(item);
    if (state === 'in_progress' || !item.output_text) return null;
    return agentOutputNode(item.output_text, ctx, { error: state === 'failed', truncated: item.output_truncated === true });
  },
};

agentToolRenderers.mcp = {
  // "server · tool", or just the tool when the harness names no server (a
  // Codex dynamic tool), then what a running task says it is doing.
  summary(item, ctx) {
    const name = agentCtxReader(ctx).mcpName(item);
    const parts = name.server ? [{ code: name.server }, { muted: '·' }, { code: name.tool }]
      : [{ code: name.tool || 'a tool' }];
    const progress = agentToolProgress(item);
    if (progress) parts.push({ muted: progress });
    return parts;
  },
  body(item, ctx) {
    const frag = document.createDocumentFragment();
    const input = item.input;
    let args = '';
    if (input !== undefined && !(input && typeof input === 'object' && !Array.isArray(input) && !Object.keys(input).length)) {
      try { args = JSON.stringify(input, null, 2); } catch (_) { args = ''; }
    }
    if (args) {
      const key = ctx && ctx.key ? ctx.key + '#args' : null;
      const d = document.createElement('details');
      d.className = 'agent-tool-args';
      d.open = !!(key && ctx.isOpen && ctx.isOpen(key));
      d.addEventListener('toggle', () => { if (key && ctx.setOpen) ctx.setOpen(key, d.open); });
      d.appendChild(el('summary', null, 'Arguments'));
      d.appendChild(el('pre', 'agent-output agent-tool-json', args));
      frag.appendChild(d);
    }
    const state = agentTypedState(item);
    if (state !== 'in_progress' && item.output_text) {
      frag.appendChild(agentOutputNode(item.output_text, ctx, { error: state === 'failed', truncated: item.output_truncated === true, part: 'result' }));
    }
    return frag;
  },
};

// Todo tools: one line, no body. The list itself is the Tasks panel.
agentToolRenderers.todo = {
  summary(item) {
    const input = agentInput(item);
    switch (item.tool_name) {
      case 'TodoWrite': {
        const todos = Array.isArray(input.todos) ? input.todos.filter((t) => t && typeof t === 'object') : [];
        const done = todos.filter((t) => t.status === 'completed').length;
        return [agentVerb(item, 'Updating tasks', 'Updated tasks', 'Update tasks'), { muted: done + '/' + todos.length }];
      }
      case 'TaskCreate': {
        const parts = [agentVerb(item, 'Adding a task', 'Added a task', 'Add a task')];
        if (input.subject) parts.push({ muted: agentStr(input.subject) });
        return parts;
      }
      case 'TaskUpdate': {
        const parts = [agentVerb(item, 'Updating a task', 'Updated a task', 'Update a task')];
        const what = [input.taskId != null ? '#' + input.taskId : '', agentStr(input.status).replace(/_/g, ' ')].filter(Boolean).join(' → ');
        if (what) parts.push({ muted: what });
        return parts;
      }
      default:
        return [agentVerb(item, 'Checking tasks', 'Checked tasks', 'Check tasks')];
    }
  },
  body() { return null; },
};

// ---------------------------------------------------------------------------
// The typed row
// ---------------------------------------------------------------------------

function agentSummaryParts(parent, parts) {
  let labelled = false;
  let first = true;
  for (const part of parts) {
    if (part == null || part === '') continue;
    if (!first) parent.appendChild(document.createTextNode(' '));
    first = false;
    if (typeof part === 'string') {
      parent.appendChild(el('span', labelled ? 'agent-tool-text' : 'agent-row-label', part));
      labelled = true;
    } else if (part.code !== undefined) {
      const code = el('code', 'agent-tool-target', String(part.code));
      code.title = String(part.code);
      parent.appendChild(code);
    } else if (part.muted !== undefined) {
      parent.appendChild(el('span', 'agent-tool-meta', String(part.muted)));
    } else if (part.nodeType) {
      parent.appendChild(part);
    }
  }
}

// "Running 12s" while a command runs; Failed, Declined, Stopped, Waiting or
// Queued; nothing once a call is done. A command sent to the background reads
// "Running in background" until its task ends, then how it ended (crow#1698).
function agentTypedChip(item, kind, ctx) {
  const bg = kind === 'command' && typeof agentBackgroundCommand === 'function'
    ? agentBackgroundCommand(item, agentCtxHarness(ctx)) : null;
  if (bg) return agentBackgroundCommandChip(bg);
  const state = agentTypedState(item);
  if (state === 'in_progress' && item.status === 'running' && kind === 'command') {
    const chip = el('span', 'agent-chip agent-chip-running', 'Running');
    if (item.started_at) {
      chip.appendChild(document.createTextNode(' '));
      const t = el('span', 'agent-timer', agentFormatDuration(Date.now() - (agentTime(item.started_at) || Date.now())));
      t.dataset.since = item.started_at;
      chip.appendChild(t);
    }
    return chip;
  }
  if (state === 'stopped') return el('span', 'agent-chip agent-chip-stopped', 'Stopped');
  if (state === 'done' && kind === 'file_change') {
    const diff = agentFileDiff(item, agentCtxHarness(ctx));
    if (diff && diff.held) return el('span', 'agent-chip agent-chip-held', 'Held for review');
  }
  return agentStateChip(item);
}

// A typed call: one line that expands to its body, or just the line when it
// has none. The same row in place and inside an open group.
function agentTypedToolRow(renderer, kind, row, ctx) {
  const item = row.item;
  const state = agentTypedState(item);
  const cls = 'agent-row agent-tool agent-typed agent-tool-' + kind.replace(/_/g, '-') + ' state-' + state + (row.live ? ' live' : '');
  const body = renderer.body ? renderer.body(item, ctx) : null;
  const hasBody = !!body && (body.nodeType !== 11 || body.childNodes.length > 0);
  const head = hasBody ? el('summary', 'agent-row-summary') : el('div', 'agent-row-summary');
  agentSummaryParts(head, renderer.summary(item, ctx) || []);
  const chip = agentTypedChip(item, kind, ctx);
  if (chip) { head.appendChild(document.createTextNode(' ')); head.appendChild(chip); }
  let node;
  if (hasBody) {
    node = agentDetails(cls, ctx);
    node.appendChild(head);
    const wrap = el('div', 'agent-row-body');
    wrap.appendChild(body);
    node.appendChild(wrap);
  } else {
    node = el('div', cls + ' agent-row-flat');
    node.appendChild(head);
  }
  node.dataset.itemId = item.item_id;
  node.dataset.tool = kind;
  return agentRedraw(ctx, node);
}

// The timeline's two tool rows draw a typed row when the tool has a renderer.
const agentGenericToolRow = agentRowRenderers.tool;
const agentGenericCallRow = agentRowRenderers.call;

function agentTypedRenderer(item, harness) {
  const kind = agentTypedToolKind(item, harness);
  const renderer = kind ? agentToolRenderers[kind] : null;
  return renderer ? { kind, renderer } : null;
}

agentRowRenderers.tool = (row, ctx) => {
  const typed = agentTypedRenderer(row.item, agentCtxHarness(ctx));
  return typed ? agentTypedToolRow(typed.renderer, typed.kind, row, ctx) : agentGenericToolRow(row, ctx);
};

agentRowRenderers.call = (row, ctx) => {
  const typed = agentTypedRenderer(row.item, agentCtxHarness(ctx));
  return typed ? agentTypedToolRow(typed.renderer, typed.kind, row, ctx) : agentGenericCallRow(row, ctx);
};

// A group's line adds what its finished file changes added and removed:
// "Edited 3 files +40 −12".
function agentGroupDiffStat(items, harness) {
  let added = 0;
  let removed = 0;
  let any = false;
  for (const item of items || []) {
    if (agentTypedToolKind(item, harness) !== 'file_change' || agentTypedState(item) !== 'done') continue;
    const diff = agentFileDiff(item, harness);
    // Only changes that were made, and whose counts are known.
    if (!diff || diff.cut || diff.held || diff.unavailable) continue;
    any = true;
    added += diff.added;
    removed += diff.removed;
  }
  return any ? { added, removed } : null;
}

const agentGenericGroupRow = agentRowRenderers['tool-group'];
agentRowRenderers['tool-group'] = (row, ctx) => {
  const stat = agentGroupDiffStat(row.items, agentCtxHarness(ctx));
  if (!stat) return agentGenericGroupRow(row, ctx);
  const extra = document.createDocumentFragment();
  extra.appendChild(document.createTextNode(' '));
  extra.appendChild(agentDiffStatNode(stat.added, stat.removed));
  return agentGenericGroupRow(row, ctx, extra);
};

// ---------------------------------------------------------------------------
// The Tasks panel: the main conversation's latest task list, above the
// composer. One line ("Tasks 3/7 · Writing the tests") until it is opened.
// ---------------------------------------------------------------------------

// { total, done, current, allDone, todos } for a todo_list item, or null.
function agentTasksSummary(list) {
  const todos = list && Array.isArray(list.todos) ? list.todos.filter((t) => t && typeof t === 'object') : null;
  if (!todos || !todos.length) return null;
  const done = todos.filter((t) => t.status === 'completed').length;
  const doing = todos.find((t) => t.status === 'in_progress');
  return {
    total: todos.length, done, todos,
    allDone: done === todos.length,
    current: doing ? (agentStr(doing.active_form) || agentStr(doing.content)) : '',
  };
}

const AGENT_TASK_MARK = { completed: '✓', in_progress: '▸', pending: '○' };
const AGENT_TASK_STATE = { completed: 'Done', in_progress: 'In progress', pending: 'Pending' };

function agentTasksPanel() {
  let panel = document.getElementById('agent-tasks');
  if (panel) return panel;
  const root = document.getElementById('agent-view');
  if (!root) return null;
  panel = el('div', 'agent-tasks');
  panel.id = 'agent-tasks';
  panel.hidden = true;
  const status = document.getElementById('agent-status');
  if (status && status.parentNode === root) root.insertBefore(panel, status);
  else root.appendChild(panel);
  return panel;
}

// Draws the panel for `view` (agent-view.js), or hides it.
function renderAgentTasks(view) {
  const panel = agentTasksPanel();
  if (!panel) return;
  const list = view && view.todoList ? view.items.get(view.todoList.id) : null;
  const summary = agentTasksSummary(list);
  if (!summary) {
    panel.hidden = true;
    panel.textContent = '';
    panel.__sig = null;
    return;
  }
  const open = !!view.tasksOpen;
  const sig = JSON.stringify([summary.todos, open]);
  if (panel.__sig === sig && !panel.hidden) return;
  panel.__sig = sig;
  panel.hidden = false;
  panel.textContent = '';
  panel.classList.toggle('open', open);
  const toggle = el('button', 'agent-tasks-toggle');
  toggle.type = 'button';
  toggle.setAttribute('aria-expanded', String(open));
  toggle.appendChild(el('span', 'agent-tasks-title', 'Tasks'));
  toggle.appendChild(document.createTextNode(' '));
  toggle.appendChild(el('span', 'agent-tasks-count', summary.done + '/' + summary.total));
  const current = summary.allDone ? 'All done' : summary.current;
  if (current) {
    toggle.appendChild(document.createTextNode(' '));
    toggle.appendChild(el('span', 'agent-tasks-sep', '·'));
    toggle.appendChild(document.createTextNode(' '));
    toggle.appendChild(el('span', 'agent-tasks-current', current));
  }
  toggle.addEventListener('click', () => {
    view.tasksOpen = !view.tasksOpen;
    renderAgentTasks(view);
  });
  panel.appendChild(toggle);
  if (!open) return;
  const ol = el('ol', 'agent-tasks-list');
  for (const t of summary.todos) {
    const status = AGENT_TASK_MARK[t.status] ? t.status : 'pending';
    const li = el('li', 'agent-task status-' + status.replace(/_/g, '-'));
    const mark = el('span', 'agent-task-mark', AGENT_TASK_MARK[status]);
    mark.title = AGENT_TASK_STATE[status];
    mark.setAttribute('aria-label', AGENT_TASK_STATE[status]);
    li.appendChild(mark);
    li.appendChild(el('span', 'agent-task-text', status === 'in_progress' && t.active_form ? t.active_form : agentStr(t.content)));
    ol.appendChild(li);
  }
  panel.appendChild(ol);
}
