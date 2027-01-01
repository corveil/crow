// The OpenCode translator (crow#2036, ADR 0050): the events of OpenCode's
// server (`GET /api/event`) to Crow's runtime event contract (ADR 0035). It
// shares the contract, the caps and the envelope with the Claude and Codex
// translators and nothing else: OpenCode's protocol is sessions, executions,
// steps and inbox items.
//
// The bridge (opencode-bridge.mjs) owns the server and the commands; it hands
// every event to `event(e)` and tells the translator about each message.
//
// Ids come from OpenCode's own, which don't change after a resume:
//
//   turn     turn:opencode:<command id>            a message Crow sent
//            turn:opencode:<assistant message id>  one OpenCode began itself
//   item     item:opencode:<session>:<assistant message>:<call id>
//            …#text<n>, …#reasoning<n>             a message's blocks
//            …#<n>                                 a patch's files after its first
//            item:opencode:<session>:<command id>  a message Crow sent
//   request  request:opencode:<permission or form id>
//
// A turn is one execution: it opens when OpenCode takes the message from its
// inbox (`session.inbox.delivered`), or, when a background job's result woke
// the agent, at the first step. It closes when the execution ends.
//
// A subagent is a session of its own, whose parent is the session that called
// it. Its items go under its task call. OpenCode runs every subagent in the
// background: the call answers at once, and the subagent's job says when it is
// done. So the call's row runs until the job ends, and a turn that ends first
// leaves it behind as a task, as it does a command in the background.

import { isAbsolute, join } from 'node:path';
import { unifiedDiffHunks } from './codex-events.mjs';
import { imageRefs } from './image-files.mjs';
import {
  COALESCE_MS, CONTRACT_VERSION, MAX_TASK_SUMMARY_BYTES, MAX_TOOL_INPUT_BYTES, MAX_TOOL_ITEM_BYTES, MAX_TOOL_OUTPUT_TEXT_BYTES,
  MAX_TOOL_RESULT_BYTES, OPENCODE_CAPABILITIES, capOutputText, capToolInput, capToolResult, commandProgram, oneLine, redactSecrets,
  utf8Prefix, wireBytes,
} from './runtime-events.mjs';

export const OPENCODE_HARNESS = 'opencode';

/** `AgentRuntimeID`'s OpenCode forms. */
export const opencodeIds = {
  turn: (nativeId) => `turn:${OPENCODE_HARNESS}:${nativeId}`,
  item: (session, nativeId) => `item:${OPENCODE_HARNESS}:${session}:${nativeId}`,
  call: (session, message, call) => opencodeIds.item(session, `${message}:${call}`),
  block: (session, message, kind, n) => `${opencodeIds.item(session, message)}#${kind}${n}`,
  request: (nativeId) => `request:${OPENCODE_HARNESS}:${nativeId}`,
};

/** Events kept for a subagent's session until its call is known. */
export const MAX_HELD_SESSIONS = 64;
export const MAX_HELD_EVENTS = 256;
/** Finished subagents kept, so later work of theirs lands under their call; the oldest are forgotten first. */
export const MAX_KEPT_SUBAGENTS = 64;

const FINAL_ITEM = new Set(['completed', 'failed', 'cancelled', 'interrupted']);
const TASK_STATUS = { completed: 'completed', failed: 'failed', interrupted: 'interrupted', cancelled: 'stopped' };
const JOB_STATUS = { completed: 'completed', error: 'failed', cancelled: 'cancelled' };

const realClock = { now: () => Date.now(), setTimeout: (fn, ms) => setTimeout(fn, ms), clearTimeout: (h) => clearTimeout(h) };

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }
function count(n) { return typeof n === 'number' && Number.isFinite(n) && n > 0 ? Math.floor(n) : 0; }
function iso(ms) { return new Date(ms).toISOString(); }

// --- Tools ------------------------------------------------------------------------

/** A server's or a tool's name as OpenCode writes it into a tool's id. */
function sanitized(name) { return name.replace(/[^a-zA-Z0-9_-]/g, '_'); }

/** `<server>_<tool>` as `{server, tool}` for one of `servers`, the longest name that fits; else null. */
export function mcpToolOf(name, servers) {
  let best = null;
  for (const server of servers) {
    const prefix = `${sanitized(server)}_`;
    if (name.startsWith(prefix) && name.length > prefix.length && (!best || prefix.length > best.prefix.length)) best = { server, prefix };
  }
  return best ? { server: best.server, tool: name.slice(best.prefix.length) } : null;
}

function defined(o) { return Object.fromEntries(Object.entries(o).filter(([, v]) => v !== undefined && v !== '')); }

/** One of OpenCode's tool calls in the contract's words: `{name, kind, input}`. */
export function opencodeTool(name, raw, servers = []) {
  const i = isRecord(raw) ? raw : {};
  switch (name) {
    case 'shell':
      return { name, kind: 'command', input: defined({ command: str(i.command), cwd: str(i.workdir), background: i.background === true ? true : undefined, timeout: i.timeout }) };
    case 'read': return { name, kind: 'file_read', input: defined({ file_path: str(i.path), offset: i.offset, limit: i.limit }) };
    case 'glob': return { name, kind: 'search', input: defined({ pattern: str(i.pattern), path: str(i.path) }) };
    case 'grep': return { name, kind: 'search', input: defined({ pattern: str(i.pattern), path: str(i.path), include: str(i.include) }) };
    case 'edit':
      return { name, kind: 'file_change', input: defined({ file_path: str(i.path), kind: 'update', old_string: i.oldString, new_string: i.newString, replace_all: i.replaceAll }) };
    case 'write': return { name, kind: 'file_change', input: defined({ file_path: str(i.path), kind: 'update', content: i.content }) };
    case 'patch': return { name, kind: 'file_change', input: i };
    case 'webfetch': return { name, kind: 'web', input: defined({ url: str(i.url) }) };
    case 'websearch': return { name, kind: 'web', input: defined({ query: str(i.query) }) };
    case 'question': return { name, kind: 'question', input: i };
    case 'subagent':
      return { name, kind: 'task', input: defined({ description: str(i.description), subagent_type: str(i.agent), prompt: str(i.prompt), model: str(i.model) }) };
    default: {
      const mcp = mcpToolOf(name, servers);
      return mcp ? { name: `mcp__${mcp.server}__${mcp.tool}`, kind: 'mcp', input: i } : { name, kind: 'other', input: i };
    }
  }
}

/** One of OpenCode's file diffs (`FileDiff.Info`) as a file change's `input` and `result`. */
export function fileDiffOf(file, cwd) {
  const named = str(file.file);
  const path = !named || isAbsolute(named) || !cwd ? named : join(cwd, named);
  const kind = file.status === 'added' ? 'add' : file.status === 'deleted' ? 'delete' : 'update';
  const patch = str(file.patch);
  const result = { type: 'file_change', change: kind === 'add' ? 'create' : 'update', file_path: path, hunks: unifiedDiffHunks(patch) };
  if (!result.hunks.length && patch.trim()) result.diff_unavailable = true;
  return { input: { file_path: path, kind }, result };
}

/** A new file's whole text as one hunk. */
function createdHunks(text) {
  const all = String(text || '').split('\n');
  if (all.at(-1) === '') all.pop();
  return all.length ? [{ old_start: 0, old_lines: 0, new_start: 1, new_lines: all.length, lines: all.map((l) => `+${l}`) }] : [];
}

function contentTexts(content) {
  return (Array.isArray(content) ? content : []).map((c) => {
    if (!isRecord(c)) return '';
    if (typeof c.text === 'string') return c.text;
    return str(c.mime).startsWith('image/') || c.type === 'image' ? '[image]' : c.type === 'file' ? `[${str(c.name) || 'file'}]` : '';
  }).filter(Boolean);
}

/** The images in a tool result, for `saveImage`: a data URL's bytes, else the file `path` it read. */
function resultImages(content, path) {
  return (Array.isArray(content) ? content : []).filter((c) => isRecord(c) && (str(c.mime).startsWith('image/') || c.type === 'image')).map((c) => {
    const uri = str(c.uri);
    const m = /^data:image\/[a-z0-9.+-]+;base64,/i.exec(uri);
    return m ? { data: uri.slice(m[0].length) } : { path };
  });
}

/** The body of a `<background-result …>` message: what the job printed or said. */
export function backgroundResultText(text) {
  const m = /^<background-result [^\n]*>\n([\s\S]*)\n<\/background-result>\s*$/.exec(str(text));
  return m ? m[1] : str(text);
}

// --- Failures and usage -------------------------------------------------------------

/** How an OpenCode error (`Session.StructuredError`) fails a turn. */
export function classifyOpencodeError(error, now = Date.now()) {
  const e = isRecord(error) ? error : {};
  const type = str(e.type);
  const status = Number.isInteger(e.status) ? e.status : null;
  let cls = 'unknown';
  let retryable;
  if (/^provider\..*(limit|quota)/.test(type) || status === 429) { cls = 'usage_limit'; retryable = type === 'provider.rate-limit'; }
  else if (type === 'provider.auth' || status === 401 || status === 403) { cls = 'permission_error'; retryable = false; }
  else if (type === 'provider.transport' || type === 'provider.timeout') { cls = 'transport_error'; retryable = true; }
  else if (/^provider\.(invalid-request|unsupported-operation|no-route|content-filter|go-access)$/.test(type) || (status !== null && status >= 400 && status < 500)) {
    cls = 'validation_error';
    retryable = false;
  } else if (type.startsWith('provider.') || (status !== null && status >= 500)) { cls = 'provider_error'; retryable = true; }
  const failure = { class: cls, message: oneLine(redactSecrets(str(e.message))) || 'OpenCode reported the turn failed.' };
  if (type) failure.code = type.slice(0, 128);
  if (retryable !== undefined) failure.retryable = retryable;
  if (cls === 'usage_limit' && Number.isFinite(e.retryAfterMs) && e.retryAfterMs > 0) failure.reset_at = iso(now + e.retryAfterMs);
  return failure;
}

/** A step's tokens. OpenCode's `input` leaves out what was cached, and its `output` the reasoning. */
export function stepTokens(tokens) {
  const t = isRecord(tokens) ? tokens : {};
  const cache = isRecord(t.cache) ? t.cache : {};
  const read = count(cache.read);
  const write = count(cache.write);
  const reasoning = count(t.reasoning);
  return { input: count(t.input) + read + write, read, write, output: count(t.output) + reasoning, reasoning };
}

function turnUsage(u) {
  const usage = { total_input_tokens: u.input, output_tokens: u.output };
  if (u.read) usage.cache_read_input_tokens = u.read;
  if (u.write) usage.cache_creation_input_tokens = u.write;
  if (u.reasoning) usage.reasoning_output_tokens = u.reasoning;
  return usage;
}

/**
 * @param {object} deps
 * @param {string}   deps.sessionId
 * @param {Function} deps.emit                 One envelope per event.
 * @param {object}  [deps.clock]
 * @param {object}  [deps.limits]
 * @param {Function} [deps.onTurnOpened]       `(turnId, message|null) => void`.
 * @param {Function} [deps.onTurnClosed]       `(turnId, status) => void`.
 * @param {Function} [deps.onDelivered]        `(message) => void`: OpenCode took it from its inbox.
 * @param {Function} [deps.onRequestCancelled] `(requestId) => void`.
 * @param {Function} [deps.onCompacted]        `() => void`: the session's context was replaced.
 * @param {Function} [deps.onChild]            `(sessionId) => void`: a subagent's session is known.
 * @param {Function} [deps.contextWindow]      `({providerID, id}) => tokens | undefined`.
 * @param {Function} [deps.log]
 * @param {Function} [deps.saveImage]          `({data} | {path}) => ref | null`: keeps an image a read opened (image-files.mjs).
 */
export function createOpencodeTranslator(deps) {
  const {
    sessionId, emit, clock = realClock, limits = {}, onTurnOpened = () => {}, onTurnClosed = () => {}, onDelivered = () => {},
    onRequestCancelled = () => {}, onCompacted = () => {}, onChild = () => {}, contextWindow = () => undefined, log = () => {},
    saveImage = () => null,
  } = deps;
  const maxInput = limits.maxToolInputBytes || MAX_TOOL_INPUT_BYTES;
  const maxOutput = limits.maxToolOutputTextBytes || MAX_TOOL_OUTPUT_TEXT_BYTES;
  const maxResult = limits.maxToolResultBytes || MAX_TOOL_RESULT_BYTES;
  const maxItem = limits.maxToolItemBytes || MAX_TOOL_ITEM_BYTES;

  let runnerSeq = 0;
  let root = null;
  let cwd = null;
  let model = null;
  let permissionMode = null;
  let servers = [];
  let lastStarted = null;
  let lastContext = null;
  /** The open turn: {id, message, startedMs, items, usage, cost, error, interruptRequested}. */
  let turn = null;
  let lastTurnId = null;
  /** item id → {snap, meta, emitted}, for rows that can still change. */
  const items = new Map();
  /** item id → {stream, buffer, timer} */
  const coalescing = new Map();
  /** native message id → message, for messages Crow sent that OpenCode hasn't delivered. */
  const undelivered = new Map();
  /** subagent session → {rec, running, jobRunning, lastMessage} */
  const children = new Map();
  /** subagent session with no call yet → its events */
  const held = new Map();
  /** job id → its call's row */
  const jobs = new Map();
  /** inbox id → the job whose result it carries */
  const results = new Map();
  /** The job whose result was delivered with no turn open: what the next turn OpenCode begins is about. */
  let wokenBy = null;
  /** request id → {req, session, itemIds} */
  const requests = new Map();
  const liveTasks = new Map();

  function stamp(type, payload) {
    runnerSeq += 1;
    emit({ v: CONTRACT_VERSION, session_id: sessionId, runner_seq: runnerSeq, at: iso(clock.now()), type, payload });
  }
  function nowIso() { return iso(clock.now()); }

  function notice(level, code, text, extra = {}) {
    const payload = { level, code, text: oneLine(redactSecrets(text), 1000) || code };
    const turnId = extra.turnId !== undefined ? extra.turnId : turn && turn.id;
    if (turnId) payload.turn_id = turnId;
    if (extra.data !== undefined) payload.data = extra.data;
    stamp('notice', payload);
  }

  // --- rows ---

  function put(rec, changes = {}) {
    Object.assign(rec.snap, changes);
    const snap = Object.fromEntries(Object.entries(rec.snap).filter(([, v]) => v !== undefined));
    const json = JSON.stringify(snap);
    if (json === rec.emitted) return;
    rec.emitted = json;
    stamp('item.upserted', snap);
    if (rec.meta.task) putTask(rec);
  }

  function newItem(snap, meta = {}) {
    const rec = { snap, meta, emitted: null };
    items.set(snap.item_id, rec);
    if (turn && snap.turn_id === turn.id) turn.items.add(snap.item_id);
    return rec;
  }

  function finish(rec, status, changes = {}) {
    flushItem(rec.snap.item_id);
    // A call still waiting on its request never ran.
    const end = rec.snap.status === 'waiting' && status === 'completed' ? 'cancelled' : status;
    const out = { status: end, completed_at: nowIso(), ...changes };
    if (rec.snap.kind === 'tool_call' && out.is_error === undefined && (end === 'failed' || end === 'cancelled')) out.is_error = true;
    if (rec.snap.tool_kind === 'command' && end === 'interrupted' && !rec.snap.result && !out.result) {
      withResult(rec, out, { type: 'command', stdout: out.output_text || rec.snap.output_text || '', stderr: '', interrupted: true });
    }
    put(rec, out);
  }

  /** Forget a row nothing will change again: one that ended outside the open turn. */
  function settle(rec) {
    if (!FINAL_ITEM.has(rec.snap.status) || (turn && turn.items.has(rec.snap.item_id))) return;
    items.delete(rec.snap.item_id);
    coalescing.delete(rec.snap.item_id);
  }

  function withResult(rec, changes, structured) {
    const room = Math.max(0, Math.min(maxResult, maxItem - wireBytes({ ...rec.snap, ...changes, result: undefined, result_truncated: true })));
    let capped = capToolResult(structured, room);
    // What JSON escapes on the wire counts too.
    const over = capped.input === undefined ? 0 : wireBytes(capped.input) - room;
    if (over > 0) capped = capToolResult(structured, Math.max(0, room - over));
    changes.result = capped.input;
    changes.result_truncated = capped.truncated || undefined;
    return changes;
  }

  function outputOf(text) {
    const out = capOutputText(text, maxOutput);
    return { output_text: out.text, output_truncated: out.truncated || undefined };
  }

  // --- streaming ---

  function flushItem(itemId) {
    const c = coalescing.get(itemId);
    if (!c) return;
    if (c.timer) { clock.clearTimeout(c.timer); c.timer = null; }
    const rec = items.get(itemId);
    const text = c.buffer;
    c.buffer = '';
    if (!text || !rec) return;
    const payload = { item_id: itemId, turn_id: rec.snap.turn_id, stream: c.stream, text };
    if (rec.snap.parent_item_id) payload.parent_item_id = rec.snap.parent_item_id;
    // A delta changes the reader's text, so the next snapshot must go out.
    rec.emitted = null;
    stamp('item.delta', payload);
  }

  function flushAll() { for (const id of Array.from(coalescing.keys())) flushItem(id); }

  function appendText(rec, stream, text) {
    if (!text) return;
    rec.snap.text = (rec.snap.text || '') + text;
    let c = coalescing.get(rec.snap.item_id);
    if (!c) { c = { stream, buffer: '', timer: null }; coalescing.set(rec.snap.item_id, c); }
    c.buffer += text;
    if (!c.timer) c.timer = clock.setTimeout(() => { c.timer = null; flushItem(rec.snap.item_id); }, COALESCE_MS);
  }

  // --- turns ---

  function openTurn(id, message, cause) {
    lastTurnId = id;
    turn = {
      id, message: message || null, startedMs: clock.now(), items: new Set(), cost: 0, error: null, interruptRequested: false,
      usage: { input: 0, read: 0, write: 0, output: 0, reasoning: 0 },
    };
    const payload = { turn_id: id, status: 'running' };
    if (message) {
      message.turnId = id;
      put(userItem(message), { turn_id: id, status: 'completed', completed_at: nowIso(), delivery: message.delivery });
      turn.items.add(message.itemId);
      payload.user_item_id = message.itemId;
    } else if (cause) payload.cause = cause;
    stamp('turn.started', payload);
    onTurnOpened(id, message || null);
  }

  function closeTurn(status, failure, { serverGone = false } = {}) {
    if (!turn) return;
    const t = turn;
    flushAll();
    // Nothing the turn asked can be answered now. A subagent's questions are its own.
    for (const [id, entry] of Array.from(requests)) if (entry.session === root || serverGone) cancelRequest(id);
    for (const id of t.items) {
      const rec = items.get(id);
      if (!rec || FINAL_ITEM.has(rec.snap.status) || rec.snap.kind === 'user_message') continue;
      if (!serverGone && outlivesTurn(rec)) { becomeTask(rec); continue; }
      // A subagent's own work goes on with it.
      if (!serverGone && rec.meta.child && children.get(rec.meta.child)?.running) continue;
      if ((rec.snap.kind === 'assistant_message' || rec.snap.kind === 'reasoning') && !rec.snap.text) { items.delete(id); continue; }
      finish(rec, status === 'completed' ? 'completed' : 'interrupted');
    }
    const payload = { turn_id: t.id, status, usage: turnUsage(t.usage), duration_ms: Math.max(0, Math.round(clock.now() - t.startedMs)) };
    if (failure) payload.failure = failure;
    if (t.cost > 0) payload.cost_usd = t.cost;
    turn = null;
    stamp('turn.completed', payload);
    for (const id of t.items) { const rec = items.get(id); if (rec) settle(rec); }
    onTurnClosed(t.id, status);
  }

  /** What goes on after its turn: a subagent at work, a command in the background. */
  function outlivesTurn(rec) {
    if (FINAL_ITEM.has(rec.snap.status) || rec.snap.status === 'waiting') return false;
    return !!rec.meta.background;
  }

  function becomeTask(rec) {
    if (rec.meta.task && !rec.meta.task.ended) return;
    rec.meta.runs = (rec.meta.runs || 0) + 1;
    const first = rec.meta.runs === 1;
    rec.meta.task = {
      id: first ? rec.snap.item_id : `${rec.snap.item_id}#run${rec.meta.runs}`,
      startedAt: first && rec.snap.started_at ? rec.snap.started_at : nowIso(), emitted: null, ended: false,
    };
    putTask(rec);
  }

  function putTask(rec) {
    const t = rec.meta.task;
    if (t.ended) return;
    const command = rec.snap.tool_kind === 'command';
    const input = isRecord(rec.snap.input) ? rec.snap.input : {};
    const status = TASK_STATUS[rec.snap.status] || 'running';
    const snap = {
      task_id: t.id, kind: command ? 'shell' : 'subagent', status,
      // Never a full command line (the contract's rule): a command is its program.
      description: command ? commandProgram(str(input.command)) || 'a command' : oneLine(str(input.description), 1000) || 'subagent',
      item_id: rec.snap.item_id, started_at: t.startedAt, is_backgrounded: true,
    };
    if (status !== 'running') {
      snap.ended_at = rec.snap.completed_at || nowIso();
      if (!command && rec.snap.output_text) snap.summary = utf8Prefix(redactSecrets(rec.snap.output_text), MAX_TASK_SUMMARY_BYTES);
    }
    const json = JSON.stringify(snap);
    if (json === t.emitted) return;
    t.emitted = json;
    if (status === 'running') liveTasks.set(t.id, snap);
    else { t.ended = true; liveTasks.delete(t.id); }
    stamp('task.updated', snap);
  }

  // --- where an event lands ---

  /** `{session, child, turnId, parentItemId}`, or null for a session that isn't this one's (or isn't known yet). */
  function contextOf(session) {
    if (session === root) return { session, child: null, turnId: turn ? turn.id : lastTurnId, parentItemId: undefined };
    const child = children.get(session);
    if (!child) return null;
    return { session, child, turnId: turn ? turn.id : child.rec.snap.turn_id, parentItemId: child.rec.snap.item_id };
  }

  function row(ctx, itemId, kind) {
    let rec = items.get(itemId);
    if (!rec) {
      rec = newItem({ item_id: itemId, turn_id: ctx.turnId, parent_item_id: ctx.parentItemId, kind, status: 'running', started_at: nowIso() },
        { child: ctx.child ? ctx.session : null });
    }
    return rec;
  }

  // --- a subagent ---

  function adopt(session, rec) {
    const known = children.get(session);
    // A follow-up to one at work joins its run: that run's call keeps it.
    if (known && known.running && known.rec !== rec) return false;
    const child = { rec, running: true, jobRunning: false, lastMessage: null };
    children.delete(session);
    children.set(session, child);
    rec.meta.background = true;
    rec.meta.childSession = session;
    jobs.set(session, rec);
    onChild(session);
    for (const [id, c] of children) {
      if (children.size <= MAX_KEPT_SUBAGENTS) break;
      if (!c.running) { children.delete(id); jobs.delete(id); }
    }
    const waiting = held.get(session);
    held.delete(session);
    for (const e of waiting || []) event(e);
    return true;
  }

  /** Whether a subagent is at work changed: its call runs, or ended with `status`. */
  function childState(session, child, running, status) {
    if (child.running === running) return;
    child.running = running;
    const { rec } = child;
    if (running) {
      // More work of its own (a command it left in the background ended), or a follow-up.
      child.lastMessage = null;
      items.set(rec.snap.item_id, rec);
      put(rec, { status: 'running', completed_at: undefined, is_error: undefined });
      if (!(turn && turn.items.has(rec.snap.item_id))) becomeTask(rec);
      return;
    }
    for (const [id, entry] of Array.from(requests)) if (entry.session === session) cancelRequest(id);
    for (const r of Array.from(items.values())) {
      if (r.meta.child !== session) continue;
      if (outlivesTurn(r)) { becomeTask(r); continue; }
      if (!FINAL_ITEM.has(r.snap.status)) finish(r, status === 'completed' ? 'completed' : 'interrupted');
      settle(r);
    }
    finish(rec, status, child.lastMessage ? { is_error: status === 'failed', ...outputOf(child.lastMessage) } : {});
    settle(rec);
  }

  // --- tools ---

  function callRec(ctx, d) {
    return items.get(opencodeIds.call(ctx.session, str(d.assistantMessageID), str(d.id)));
  }

  /** The row of a call, made when OpenCode names it, and shown once its input is known. */
  function toolRow(ctx, d, name) {
    const rec = row(ctx, opencodeIds.call(ctx.session, str(d.assistantMessageID), str(d.id)), 'tool_call');
    if (name) rec.meta.tool = name;
    return rec;
  }

  function toolCalled(ctx, d) {
    const rec = toolRow(ctx, d);
    rec.meta.input = isRecord(d.input) ? d.input : {};
    const t = opencodeTool(rec.meta.tool || 'tool', rec.meta.input, servers);
    if (t.input.file_path && cwd && !isAbsolute(t.input.file_path)) t.input.file_path = join(cwd, t.input.file_path);
    const capped = capToolInput(t.input, maxInput);
    put(rec, { tool_name: t.name, tool_kind: t.kind, input: capped.input, input_truncated: capped.truncated || undefined });
  }

  function toolProgress(ctx, d) {
    const rec = callRec(ctx, d);
    const meta = isRecord(d.metadata) ? d.metadata : {};
    if (!rec) return;
    if (rec.meta.tool === 'subagent' && str(meta.sessionID)) adopt(meta.sessionID, rec);
    else if (rec.meta.tool === 'shell' && str(meta.shellID)) { rec.meta.job = meta.shellID; jobs.set(meta.shellID, rec); }
  }

  /** A file change's rows: one per file, the first the call's own, each with its diff. */
  function putFiles(rec, files, ctx, changes) {
    const list = files.filter(isRecord).filter((f) => f.more !== true);
    list.forEach((file, n) => {
      const { input, result } = fileDiffOf(file, cwd);
      let r = rec;
      if (n > 0) {
        const id = `${rec.snap.item_id}#${n}`;
        r = items.get(id) || row({ ...ctx, turnId: rec.snap.turn_id }, id, 'tool_call');
        Object.assign(r.snap, { tool_name: rec.snap.tool_name, tool_kind: 'file_change', status: rec.snap.status });
        rec.meta.files = Math.max(rec.meta.files || 0, n);
      }
      const out = { ...changes, input: { ...(rec.meta.tool === 'patch' || n > 0 ? {} : r.snap.input), ...input } };
      put(r, withResult(r, out, result));
      if (n > 0) settle(r);
    });
    return list.length > 0;
  }

  /** The other files' rows of a patch end as the call does. */
  function fileRows(rec) {
    const out = [];
    for (let n = 1; n <= (rec.meta.files || 0); n += 1) { const r = items.get(`${rec.snap.item_id}#${n}`); if (r) out.push(r); }
    return out;
  }

  function toolSuccess(ctx, d) {
    const rec = toolRow(ctx, d);
    if (!rec.snap.tool_name) toolCalled(ctx, { ...d, input: {} });
    const meta = isRecord(d.metadata) ? d.metadata : {};
    const texts = contentTexts(d.content);
    const { tool } = rec.meta;
    if (tool === 'subagent' && meta.status === 'running' && str(meta.sessionID)) {
      // The subagent works on: its job ends this row. A follow-up to one already at work is done here.
      if (rec.meta.childSession || adopt(meta.sessionID, rec)) return;
    }
    if (tool === 'shell' && meta.status === 'running') {
      rec.meta.background = true;
      if (str(meta.shellID)) { rec.meta.job = meta.shellID; jobs.set(meta.shellID, rec); }
      // It ended before its call answered.
      if (rec.meta.ended) jobEnded(rec, rec.meta.ended);
      return;
    }
    const changes = { status: 'completed', completed_at: nowIso(), is_error: false };
    if (tool === 'shell') {
      jobs.delete(rec.meta.job);
      const exit = Number.isInteger(meta.exit) ? meta.exit : undefined;
      // The first text is what it printed; the rest is OpenCode's note about how it ended, which the exit code says.
      Object.assign(changes, outputOf(exit === undefined ? texts.join('\n\n') : texts[0] || ''));
      if (exit !== 0) Object.assign(changes, { status: 'failed', is_error: true });
      if (exit !== undefined) withResult(rec, changes, { type: 'command', exit_code: exit });
      put(rec, changes);
    } else if (rec.snap.tool_kind === 'file_change') {
      Object.assign(changes, outputOf(texts.join('\n')));
      if (!(Array.isArray(meta.files) && putFiles(rec, meta.files, ctx, changes))) {
        // `write` reports no diff. The one shown for its approval stands; a new file is its content.
        if (tool === 'write' && !rec.snap.result) {
          const created = /^Created\b/.test(texts[0] || '');
          const path = str(isRecord(rec.snap.input) && rec.snap.input.file_path);
          changes.input = { ...rec.snap.input, kind: created ? 'add' : 'update' };
          withResult(rec, changes, created
            ? { type: 'file_change', change: 'create', file_path: path, hunks: createdHunks(rec.meta.input && rec.meta.input.content) }
            : { type: 'file_change', change: 'update', file_path: path, hunks: [], diff_unavailable: true });
        }
        put(rec, changes);
      }
      for (const r of fileRows(rec)) if (!FINAL_ITEM.has(r.snap.status)) finish(r, 'completed');
    } else {
      if (tool === 'read') {
        const path = str(isRecord(rec.snap.input) && rec.snap.input.file_path);
        changes.images = imageRefs(resultImages(d.content, path).map((image) => saveImage(image)));
      }
      put(rec, { ...changes, ...outputOf(texts.join('\n')) });
    }
    rec.meta.input = null;
    settle(rec);
  }

  function toolFailed(ctx, d) {
    const id = opencodeIds.call(ctx.session, str(d.assistantMessageID), str(d.id));
    // A call cut by a crash fails when the session next runs: its row ended with the turn it was in.
    if (!items.has(id)) return;
    const rec = items.get(id);
    if (!rec.snap.tool_name) toolCalled(ctx, { ...d, input: {} });
    const error = isRecord(d.error) ? d.error : {};
    const type = str(error.type);
    const status = rec.meta.declined || type === 'permission.rejected' ? 'cancelled' : type === 'aborted' || (turn && turn.interruptRequested && !ctx.child) ? 'interrupted' : 'failed';
    const text = [...contentTexts(d.content), str(error.message)].filter(Boolean).join('\n\n');
    jobs.delete(rec.meta.job);
    if (rec.meta.childSession) { jobs.delete(rec.meta.childSession); children.delete(rec.meta.childSession); }
    rec.meta.background = false;
    finish(rec, status, { ...outputOf(text), is_error: status !== 'interrupted' });
    for (const r of fileRows(rec)) if (!FINAL_ITEM.has(r.snap.status)) finish(r, status);
    settle(rec);
  }

  // --- jobs ---

  function jobUpdated(info) {
    if (!isRecord(info)) return;
    const rec = jobs.get(str(info.id));
    if (!rec) return;
    const status = JOB_STATUS[info.status];
    if (info.kind === 'subagent') {
      const session = str(info.childSessionID) || str(info.id);
      const child = children.get(session);
      if (!child) return;
      child.jobRunning = !status;
      childState(session, child, !status, status || 'completed');
      return;
    }
    if (!status) return;
    // One the turn still waits on ends with its call.
    if (rec.meta.background) jobEnded(rec, status);
    else rec.meta.ended = status;
  }

  /** A command in the background ended. What it printed comes with its result message. */
  function jobEnded(rec, status) {
    if (FINAL_ITEM.has(rec.snap.status)) return;
    finish(rec, status, rec.meta.result || {});
    settle(rec);
    if (rec.meta.result) jobs.delete(rec.meta.job);
  }

  /** A background job's result is on its way to the agent: it is also what its row shows. */
  function backgroundResult(inboxId, payload) {
    const meta = isRecord(payload.metadata) ? payload.metadata : {};
    const id = str(meta.jobID) || str(meta.shellID) || str(meta.childID);
    const rec = jobs.get(id);
    if (!rec) return;
    results.set(inboxId, rec.meta.task ? rec.meta.task.id : null);
    if (rec.meta.childSession) return;
    const exit = Number.isInteger(meta.exit) ? meta.exit : undefined;
    const body = backgroundResultText(payload.text);
    const changes = outputOf(Number.isInteger(meta.outputLength) ? body.slice(0, meta.outputLength) : body);
    if (exit !== undefined) {
      withResult(rec, changes, { type: 'command', exit_code: exit });
      if (exit !== 0) changes.is_error = true;
    }
    rec.meta.result = changes;
    if (FINAL_ITEM.has(rec.snap.status)) {
      // The row ended as the job said, and gains what the command printed.
      put(rec, changes);
      jobs.delete(id);
    }
  }

  // --- messages, reasoning, steps ---

  function block(ctx, d, kind, itemKind, phase) {
    const id = opencodeIds.block(ctx.session, str(d.assistantMessageID), kind, Number.isInteger(d.ordinal) ? d.ordinal : 0);
    if (phase === 'started') {
      const rec = row(ctx, id, itemKind);
      if (rec.snap.text) {
        // The step was tried again from its start.
        flushItem(id);
        put(rec, { text: '', status: 'running', completed_at: undefined });
      }
      return;
    }
    const known = items.get(id);
    if (phase === 'delta') {
      const rec = known || row(ctx, id, itemKind);
      if (!FINAL_ITEM.has(rec.snap.status)) appendText(rec, kind === 'text' ? 'text' : 'thinking', str(d.delta));
      return;
    }
    const text = str(d.text) || (known ? known.snap.text : '');
    // Thinking the model kept to itself: nothing to show.
    if (!text) { items.delete(id); return; }
    const rec = known || row(ctx, id, itemKind);
    flushItem(id);
    coalescing.delete(id);
    put(rec, { text, status: 'completed', completed_at: nowIso() });
    if (ctx.child && kind === 'text') ctx.child.lastMessage = text;
    settle(rec);
  }

  function addUsage(d) {
    if (!turn || !isRecord(d.tokens)) return;
    const t = stepTokens(d.tokens);
    for (const key of Object.keys(turn.usage)) turn.usage[key] += t[key];
    if (typeof d.cost === 'number' && Number.isFinite(d.cost) && d.cost > 0) turn.cost += d.cost;
  }

  function context(d) {
    if (!isRecord(d.tokens)) return;
    const t = stepTokens(d.tokens);
    const c = { used_tokens: t.input + t.output };
    const window = stepModel ? contextWindow(stepModel) : undefined;
    if (Number.isInteger(window) && window > 0) c.window_tokens = window;
    const json = JSON.stringify(c);
    if (json === lastContext) return;
    lastContext = json;
    stamp('usage.updated', turn ? { context: c, turn_id: turn.id } : { context: c });
  }
  let stepModel = null;

  // --- events ---

  /** One event from OpenCode. Anything Crow doesn't show is ignored. */
  function event(e) {
    const d = isRecord(e.data) ? e.data : {};
    if (e.type === 'experimental.job.updated') { jobUpdated(d.info); return; }
    if (e.type === 'session.created') {
      const parent = str(d.parentID);
      if (parent && (parent === root || children.has(parent)) && !children.has(d.sessionID) && !held.has(d.sessionID)) {
        if (held.size >= MAX_HELD_SESSIONS) held.delete(held.keys().next().value);
        held.set(d.sessionID, []);
      }
      return;
    }
    const session = str(d.sessionID);
    const waiting = held.get(session);
    if (waiting) {
      if (waiting.length < MAX_HELD_EVENTS) waiting.push(e);
      else log(`opencode: dropped a ${e.type} event of subagent ${session}: nothing claimed it`);
      return;
    }
    const ctx = session ? contextOf(session) : null;
    if (!ctx) return;
    switch (e.type) {
      case 'session.inbox.enqueued':
        if (isRecord(d.item) && d.item.type === 'synthetic' && isRecord(d.item.payload)) backgroundResult(str(d.inboxID), d.item.payload);
        return;
      case 'session.inbox.delivered': if (!ctx.child) delivered(str(d.inboxID)); return;
      case 'session.execution.started':
        if (ctx.child && !ctx.child.jobRunning) childState(session, ctx.child, true);
        return;
      case 'session.execution.succeeded': executionEnded(ctx, 'completed'); return;
      case 'session.execution.failed': executionEnded(ctx, 'failed', d.error); return;
      case 'session.execution.interrupted': executionEnded(ctx, 'interrupted', null, str(d.reason)); return;
      case 'session.step.started':
        if (ctx.child) return;
        stepModel = isRecord(d.model) ? d.model : null;
        if (stepModel) model = `${str(stepModel.providerID)}/${str(stepModel.id)}`;
        if (!turn) {
          const cause = wokenBy ? { kind: 'task_notification', ...(wokenBy.taskId ? { task_id: wokenBy.taskId } : {}) } : { kind: 'other' };
          openTurn(opencodeIds.turn(str(d.assistantMessageID)), null, cause);
        }
        wokenBy = null;
        return;
      case 'session.step.ended': addUsage(d); if (!ctx.child) context(d); return;
      case 'session.step.failed':
        addUsage(d);
        if (!ctx.child && turn) turn.error = d.error;
        return;
      case 'session.text.started': block(ctx, d, 'text', 'assistant_message', 'started'); return;
      case 'session.text.delta': block(ctx, d, 'text', 'assistant_message', 'delta'); return;
      case 'session.text.ended': block(ctx, d, 'text', 'assistant_message', 'ended'); return;
      case 'session.reasoning.started': block(ctx, d, 'reasoning', 'reasoning', 'started'); return;
      case 'session.reasoning.delta': block(ctx, d, 'reasoning', 'reasoning', 'delta'); return;
      case 'session.reasoning.ended': block(ctx, d, 'reasoning', 'reasoning', 'ended'); return;
      case 'session.tool.input.started': toolRow(ctx, d, str(d.name)); return;
      case 'session.tool.called': toolCalled(ctx, d); return;
      case 'session.tool.progress': toolProgress(ctx, d); return;
      case 'session.tool.success': toolSuccess(ctx, d); return;
      case 'session.tool.failed': toolFailed(ctx, d); return;
      case 'session.retry.scheduled': {
        const error = isRecord(d.error) ? d.error : {};
        notice('warning', 'api_retry', `OpenCode is retrying the model request: ${str(error.message) || 'it failed'}`,
          { turnId: ctx.turnId, ...(str(error.type) ? { data: { code: error.type } } : {}) });
        return;
      }
      case 'session.compaction.ended':
        addUsage(d);
        if (ctx.child) return;
        lastContext = null;
        notice('info', 'compacted', 'OpenCode compacted the conversation to free context.', { data: { trigger: str(d.reason) || 'auto' } });
        onCompacted();
        return;
      case 'session.compaction.failed':
        addUsage(d);
        if (!ctx.child) notice('warning', 'compact_failed', `OpenCode couldn't compact the conversation: ${str(isRecord(d.error) && d.error.message) || 'it failed'}`);
        return;
      default:
    }
  }

  const failedServers = new Set();
  /** The session's MCP servers as `GET /api/mcp` lists them: their names, and which didn't start. */
  function mcpServers(list) {
    const known = list.filter((m) => isRecord(m) && str(m.name));
    servers = known.map((m) => m.name);
    for (const { name, status } of known) {
      const now = isRecord(status) ? status : {};
      if (now.status !== 'failed' && now.status !== 'needs_auth') { failedServers.delete(name); continue; }
      if (failedServers.has(name)) continue;
      failedServers.add(name);
      notice('warning', 'mcp_server_failed', now.status === 'needs_auth'
        ? `The MCP server ${name} needs you to sign in, which Crow can't do for you: its tools are missing from this session.`
        : `The MCP server ${name} didn't start${str(now.error) ? `: ${now.error}` : '.'}`, { data: { server: name } });
    }
  }

  function delivered(inboxId) {
    const message = undelivered.get(inboxId);
    if (message) {
      undelivered.delete(inboxId);
      if (turn) {
        message.turnId = turn.id;
        turn.items.add(message.itemId);
        put(userItem(message), { turn_id: turn.id, status: 'completed', completed_at: nowIso() });
      } else openTurn(opencodeIds.turn(message.commandId), message);
      message.text = undefined;
      message.images = undefined;
      onDelivered(message);
      return;
    }
    if (results.has(inboxId)) {
      if (!turn) wokenBy = { taskId: results.get(inboxId) };
      results.delete(inboxId);
    }
  }

  function executionEnded(ctx, status, error, reason) {
    if (ctx.child) {
      if (status === 'failed' && error) ctx.child.lastMessage = ctx.child.lastMessage || str(error.message);
      // Its job says when it is done; one with no job (a later round of its own) is done now.
      if (!ctx.child.jobRunning) childState(ctx.session, ctx.child, false, status);
      return;
    }
    wokenBy = null;
    if (!turn) return;
    if (status === 'failed') { closeTurn('failed', classifyOpencodeError(error || turn.error, clock.now())); return; }
    if (status === 'interrupted' && !turn.interruptRequested && reason && reason !== 'user') {
      notice('warning', 'turn_interrupted', reason === 'inactivity' ? 'OpenCode stopped the turn: the model said nothing for too long.' : `OpenCode stopped the turn (${reason}).`);
    }
    closeTurn(status);
  }

  // --- the bridge's side ---

  function sessionStarted({ conversationId, model: m, permissionMode: mode, cwd: dir, harnessVersion }) {
    root = conversationId;
    model = m || null;
    permissionMode = mode || null;
    cwd = dir || null;
    const payload = { conversation_id: root, harness: OPENCODE_HARNESS, capabilities: OPENCODE_CAPABILITIES };
    if (model) payload.model = model;
    if (permissionMode) payload.permission_mode = permissionMode;
    if (cwd) payload.cwd = cwd;
    if (harnessVersion) payload.harness_version = harnessVersion;
    // A new server on the same session (after a force stop) says nothing new.
    const json = JSON.stringify(payload);
    if (json === lastStarted) return;
    lastStarted = json;
    stamp('session.started', payload);
  }

  function userItem(message) {
    return items.get(message.itemId) || newItem({
      item_id: message.itemId, turn_id: opencodeIds.turn(message.commandId), kind: 'user_message', status: 'pending', started_at: message.startedAt,
      text: message.text, images: message.images && message.images.length ? message.images : undefined, delivery: message.delivery,
    });
  }

  /** A message Crow sent. One that waits (`wait`) shows at once, pending: in the running turn, else under its own. */
  function userMessage({ commandId, text, images, delivery, wait }) {
    const message = { commandId, itemId: opencodeIds.item(root, commandId), text, images, delivery, startedAt: nowIso(), turnId: null };
    if (wait) put(userItem(message), turn ? { turn_id: turn.id } : {});
    return message;
  }

  /** OpenCode's inbox is about to get `message` as `nativeId`: its delivery opens or joins a turn. */
  function expectDelivery(nativeId, message) { undelivered.set(nativeId, message); }
  function dropDelivery(nativeId) { undelivered.delete(nativeId); }

  /** A message never ran: a turn of its own fails at once, naming why (inside the open turn, when there is one). */
  function turnStartFailed(message, why, { class: cls = 'unknown', code = 'turn_start_failed' } = {}) {
    const failure = { class: cls, message: oneLine(redactSecrets(why)) || 'OpenCode didn\'t start the turn.', code };
    if (!turn) {
      openTurn(opencodeIds.turn(message.commandId), message);
      closeTurn('failed', failure);
      return;
    }
    const rec = userItem(message);
    put(rec, { status: 'failed', completed_at: nowIso() });
    notice('error', 'turn_start_failed', `OpenCode didn't start the turn: ${failure.message}`);
    items.delete(message.itemId);
  }

  function messageCancelled(message) {
    if (message.turnId) return;
    put(userItem(message), { status: 'cancelled', completed_at: nowIso() });
    items.delete(message.itemId);
  }

  /** A steer the turn ended without: it waits for a turn of its own. */
  function requeued(message) {
    message.delivery = 'queue';
    put(userItem(message), { delivery: 'queue', status: 'pending', turn_id: opencodeIds.turn(message.commandId) });
  }

  /** The server is gone, stopped or crashed: the open turn was cut, so it ends `interrupted`. The bridge says why it went. */
  function serverGone() {
    undelivered.clear();
    results.clear();
    wokenBy = null;
    closeTurn('interrupted', undefined, { serverGone: true });
    for (const id of Array.from(requests.keys())) cancelRequest(id);
    for (const rec of Array.from(items.values())) {
      if (rec.snap.kind === 'user_message') continue;
      if (!FINAL_ITEM.has(rec.snap.status) && (rec.snap.text || rec.emitted !== null)) finish(rec, 'interrupted');
      items.delete(rec.snap.item_id);
    }
    coalescing.clear();
    children.clear();
    jobs.clear();
    held.clear();
  }

  // --- requests ---

  /** The tool call a request is about: `{tool, name, input}`, for its description; null when it names none. */
  function callOf(session, messageId, callId) {
    const rec = messageId && callId ? items.get(opencodeIds.call(session, messageId, callId)) : null;
    return rec ? { tool: rec.meta.tool, name: rec.snap.tool_name, input: rec.meta.input } : null;
  }

  /** The MCP call of `server` still running: what its elicitation is about. */
  function mcpCall(server) {
    let found = null;
    for (const rec of items.values()) {
      if (rec.snap.tool_kind === 'mcp' && !FINAL_ITEM.has(rec.snap.status) && str(rec.snap.tool_name).startsWith(`mcp__${server}__`)) found = rec;
    }
    return found;
  }

  /** OpenCode asks (opencode-requests.mjs): the call it holds up waits, and `request.opened` goes out. */
  function requestOpened(desc) {
    let rec = desc.messageId && desc.callId ? items.get(opencodeIds.call(desc.session, desc.messageId, desc.callId)) : null;
    if (!rec && desc.mcpServer) rec = mcpCall(desc.mcpServer);
    // What it is about to change, for the operator to read before they answer.
    if (rec && desc.files && !FINAL_ITEM.has(rec.snap.status)) putFiles(rec, desc.files, contextOf(desc.session) || contextOf(root), {});
    const session = rec && rec.meta.child ? rec.meta.child : contextOf(desc.session) ? desc.session : root;
    const requestId = opencodeIds.request(desc.native.id);
    const req = {
      request_id: requestId, turn_id: (rec && rec.snap.turn_id) || (turn && turn.id) || lastTurnId || opencodeIds.turn(desc.native.id),
      kind: desc.kind, status: 'pending', response_capability: { type: 'live', supports_feedback: desc.supportsFeedback === true }, created_at: nowIso(),
    };
    if (rec) req.item_id = rec.snap.item_id;
    const toolName = (desc.mcpServer && rec && rec.snap.tool_name) || desc.toolName;
    if (toolName) req.tool_name = toolName;
    if (desc.reason) req.reason = redactSecrets(desc.reason);
    if (desc.command) req.command = desc.command;
    if (desc.cwd) req.cwd = desc.cwd;
    if (desc.blockedPath) req.blocked_path = desc.blockedPath;
    if (desc.offered) req.offered_decisions = [...desc.offered];
    if (desc.questions) req.questions = desc.questions;
    const itemIds = [];
    if (rec && desc.waitItem) {
      for (const r of [rec, ...fileRows(rec)]) {
        if (FINAL_ITEM.has(r.snap.status)) continue;
        put(r, { status: 'waiting' });
        itemIds.push(r.snap.item_id);
      }
    }
    requests.set(requestId, { req, session, itemIds });
    stamp('request.opened', { ...req });
    return { ...req };
  }

  function requestResolved(requestId, { status, decision, feedback, answers } = {}) {
    const entry = requests.get(requestId);
    if (!entry) return false;
    requests.delete(requestId);
    Object.assign(entry.req, { status, resolved_at: nowIso() }, decision && { decision }, feedback && { feedback }, answers && { answers });
    stamp('request.resolved', { ...entry.req });
    const goesOn = status === 'resolved' && decision !== 'decline' && decision !== 'cancel';
    for (const id of entry.itemIds) {
      const rec = items.get(id);
      if (!rec || rec.snap.status !== 'waiting') continue;
      if (goesOn) put(rec, { status: 'running' });
      else if (status === 'resolved') rec.meta.declined = true;
    }
    return true;
  }

  function cancelRequest(requestId) {
    if (requestResolved(requestId, { status: 'cancelled' })) onRequestCancelled(requestId);
  }

  /** The job behind a live task, `{job}`, or null. */
  function jobOfTask(taskId) {
    for (const rec of items.values()) {
      const t = rec.meta.task;
      if (t && !t.ended && t.id === taskId) return rec.meta.childSession || rec.meta.job || null;
    }
    return null;
  }

  return {
    event, sessionStarted, userMessage, expectDelivery, dropDelivery, turnStartFailed, messageCancelled, requeued, serverGone, notice, flushAll,
    requestOpened, requestResolved, cancelRequest, callOf, jobOfTask,
    mcpServers,
    setPermissionMode(mode) { permissionMode = mode; },
    /** The operator asked to interrupt the open turn. */
    interruptRequested() { if (turn) turn.interruptRequested = true; },
    request(requestId) { const entry = requests.get(requestId); return entry ? { ...entry.req } : null; },
    /** Whether a pending request is the session's own, not a subagent's. */
    requestIsMain(requestId) { const entry = requests.get(requestId); return !!entry && entry.session === root; },
    isOurs(session) { return session === root || children.has(session) || held.has(session); },
    sessionEnded(reason, exitCode) { stamp('session.ended', Number.isInteger(exitCode) ? { reason, exit_code: exitCode } : { reason }); },
    get openTurnId() { return turn ? turn.id : null; },
    get openMessage() { return turn ? turn.message : null; },
    get interruptRequestedNow() { return !!(turn && turn.interruptRequested); },
    get childSessions() { return Array.from(children.keys()); },
    get pendingRequestIds() { return Array.from(requests.keys()); },
    get conversationId() { return root; },
    get model() { return model; },
    get permissionMode() { return permissionMode; },
    get hasStarted() { return lastStarted !== null; },
    get liveTasks() { return Array.from(liveTasks.values()); },
    get waitingMessages() { return 0; },
    /** What the translator still holds, for leak tests. */
    get held() {
      return { items: items.size, coalescing: coalescing.size, requests: requests.size, jobs: jobs.size, results: results.size, undelivered: undelivered.size, children: children.size, heldSessions: held.size };
    },
  };
}
