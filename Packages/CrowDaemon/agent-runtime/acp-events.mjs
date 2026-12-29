// The ACP translator (crow#2041, ADR 0050): what an agent says over the Agent
// Client Protocol to Crow's runtime event contract (ADR 0035). It shares the
// contract, the caps and the envelope with the other harnesses' translators.
//
// The bridge (acp-bridge.mjs) owns the process and the commands. It hands
// every notification to `event(method, params)`, and tells the translator
// when a prompt is sent and answered: ACP has no message that says a turn
// began, and a turn ends with the prompt's answer.
//
// Ids, for a profile whose id is `x`. Each comes from what the agent or Crow
// named, or from its place in the turn, so an event that comes twice lands on
// the row it made the first time:
//
//   turn     turn:x:<command id>
//   item     item:x:<session>:<tool call id>
//            …#<n>                                a call's files after its first
//            item:x:<session>:<message id>#text   when the agent names its messages, else
//            item:x:<session>:<turn>#text<n>      the turn's n-th block (#reasoning likewise)
//            item:x:<session>:<turn>#todo_list    its plan
//            item:x:<session>:<command id>        a message Crow sent
//   request  request:x:<session>:<start of the process>-<JSON-RPC id>, and -<n> for an id used again
//
// A repeated chunk of text can't be told from new text unless the agent
// numbers its updates (a profile's `eventId`); then it is dropped.
//
// **Subagents.** ACP sends every session's updates down one connection, each
// under its own session id, and says nothing about which tool call started a
// session. So updates are sorted by session id. A profile's `read` says that a
// session is a subagent's, and, when the agent tells it, by which call. Until
// that is known its updates wait. With exactly one subagent call running that
// has no session yet, that one is the call.
//
// **Facts** a profile's `read(method, params)` may return, in a list:
//
//   {type: 'subagent', session, parent?, call?}     a session is a subagent's; `call` is the tool call id in `parent`
//   {type: 'subagent_ended', session, status}       'completed', 'failed' or 'cancelled'
//   {type: 'compacted'}                             the context was replaced
//   {type: 'notice', level, code, text, data?}
//   {type: 'context', used, window?}                tokens in the context now
//   {type: 'turn_ended', status}                    how a replayed turn ended (acp-history.mjs)
//
// **Turns the agent starts by itself** (a profile's `startsTurns`): after a
// background command ends, or on a schedule. ACP has no message for one, and
// no end: what comes is text and calls with no prompt open. So the first of
// those opens a turn that no message began, and the turn ends once the agent
// has been quiet for SELF_TURN_QUIET_MS with nothing running and nothing
// asked. That is a guess, and a notice in the turn says so. If the agent goes
// on after that, another turn opens. A message sent into such a turn makes it
// an ordinary one, which its answer ends.
//
// **Work that goes on after its turn** (a profile's `leftRunning`) is a task
// (`task.updated`), as it is for the other agents: crowd and the runner stop
// no agent for being idle while it has one. The call's row stays open too. Both
// end when the agent says how the call ended, or with the process.

import { isAbsolute, join } from 'node:path';
import { AUTH_REQUIRED, rpcErrorText } from './acp-client.mjs';
import { imageRefs } from './image-files.mjs';
import {
  COALESCE_MS, CONTRACT_VERSION, MAX_TOOL_INPUT_BYTES, MAX_TOOL_ITEM_BYTES, MAX_TOOL_OUTPUT_TEXT_BYTES, MAX_TOOL_RESULT_BYTES,
  capOutputText, capToolInput, capToolResult, commandProgram, oneLine, redactSecrets, wireBytes,
} from './runtime-events.mjs';
import { textDiffHunks } from './text-diff.mjs';

/** Updates kept for a subagent whose call isn't known yet. */
export const MAX_HELD_EVENTS = 256;
/** The notice in a turn some of whose subagent rows aren't shown. */
export const LEFT_OUT_CODE = 'subagent_rows_left_out';
/** Sessions kept: subagents, and sessions nothing has claimed. The oldest go first. */
export const MAX_KEPT_SESSIONS = 64;
/** A turn the agent started by itself is over after this long without a word, a running call or an open request. */
export const SELF_TURN_QUIET_MS = 30_000;
/** The same once there is a sign that it ended: it failed, or the operator interrupted it or turned an approval down. */
export const SELF_TURN_STOPPED_MS = 2_000;
export const SELF_TURN_CODE = 'turn_end_unknown';
/** Ended rows and seen event ids remembered, so that a repeat changes nothing. */
export const MAX_REMEMBERED = 4096;

const FINAL_ITEM = new Set(['completed', 'failed', 'cancelled', 'interrupted']);
const TASK_STATUS = { completed: 'completed', failed: 'failed', interrupted: 'interrupted', cancelled: 'stopped' };
const TOOL_KINDS = {
  read: 'file_read', edit: 'file_change', delete: 'file_change', move: 'file_change', search: 'search', execute: 'command', fetch: 'web',
};
const NO_USAGE = Object.freeze({ input: 0, read: 0, write: 0, output: 0, reasoning: 0 });

const realClock = { now: () => Date.now(), setTimeout: (fn, ms) => setTimeout(fn, ms), clearTimeout: (h) => clearTimeout(h) };

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }
function count(n) { return typeof n === 'number' && Number.isFinite(n) && n > 0 ? Math.floor(n) : 0; }
function iso(ms) { return new Date(ms).toISOString(); }
/** A native id as part of a contract id, which has no spaces. */
function part(id) { return String(id).replace(/\s/g, (c) => encodeURIComponent(c)); }

/** The id forms of one harness. */
export function acpIds(harness) {
  const item = (session, nativeId) => `item:${harness}:${part(session)}:${part(nativeId)}`;
  return {
    turn: (nativeId) => `turn:${harness}:${part(nativeId)}`,
    item,
    message: (session, messageId, kind) => `${item(session, messageId)}#${kind}`,
    block: (session, turn, kind, n) => `${item(session, turn)}#${kind}${n}`,
    todoList: (session, turn) => `${item(session, turn)}#todo_list`,
    request: (session, nativeId) => `request:${harness}:${part(session)}:${part(nativeId)}`,
  };
}

// --- Reading -----------------------------------------------------------------------

/** One content block as text: what isn't text is named, never drawn. */
export function contentText(c) {
  if (!isRecord(c)) return '';
  switch (c.type) {
    case 'text': return str(c.text);
    case 'image': return '[image]';
    case 'audio': return '[audio]';
    case 'resource_link': return `[${str(c.name) || 'file'}](${str(c.uri)})`;
    case 'resource': return isRecord(c.resource) ? str(c.resource.text) || `[${str(c.resource.uri) || 'file'}]` : '';
    default: return '';
  }
}

/**
 * A tool call, as its updates add up, in the contract's words:
 * `{name, kind, input, output, exitCode, diffs}`. The profile's `tool` has the last word.
 */
export function readToolCall(profile, call) {
  const content = Array.isArray(call.content) ? call.content.filter(isRecord) : [];
  const diffs = content.filter((c) => c.type === 'diff' && str(c.path));
  const place = Array.isArray(call.locations) ? call.locations.find((l) => isRecord(l) && str(l.path)) : null;
  const raw = isRecord(call.rawInput) ? call.rawInput : call.rawInput == null ? {} : { input: call.rawInput };
  const kind = TOOL_KINDS[call.kind] || (diffs.length ? 'file_change' : 'other');
  const input = { ...raw };
  if (kind === 'file_read' || kind === 'file_change') {
    const path = str(raw.file_path) || str(raw.path) || (diffs[0] ? diffs[0].path : '') || (place ? place.path : '');
    if (path) input.file_path = path;
  }
  // Before a call runs, its content describes it. What it printed comes after.
  const started = call.status && call.status !== 'pending';
  const texts = content.filter((c) => c.type === 'content').map((c) => contentText(c.content)).filter(Boolean);
  let output = started ? texts.join('\n') : '';
  if (started && !content.length && call.rawOutput != null) output = typeof call.rawOutput === 'string' ? call.rawOutput : JSON.stringify(call.rawOutput);
  const own = (profile.tool && profile.tool(call)) || {};
  return {
    name: oneLine(str(own.name) || str(call.name) || str(call.title), 200) || 'tool',
    kind: own.kind || kind, input: own.input || input, output: typeof own.output === 'string' ? own.output : output,
    exitCode: Number.isInteger(own.exitCode) ? own.exitCode : undefined, diffs,
  };
}

/** A failed turn's `failure` from an HTTP status or an error's kind: what profiles build theirs with. */
export function failureOf({ status = null, code = '', message = '' }) {
  let cls = 'unknown';
  let retryable;
  if (status === 429) { cls = 'usage_limit'; retryable = true; }
  else if (status === 401 || status === 403) { cls = 'permission_error'; retryable = false; }
  else if (status !== null && status >= 500) { cls = 'provider_error'; retryable = true; }
  else if (status !== null && status >= 400) { cls = 'validation_error'; retryable = false; }
  const failure = { class: cls, message: oneLine(redactSecrets(message)) || 'The agent reported the turn failed.' };
  if (code) failure.code = String(code).slice(0, 128);
  if (retryable !== undefined) failure.retryable = retryable;
  return failure;
}

function unsteerable(capabilities) {
  return { ...capabilities, turns: { ...capabilities.turns, supports_active_steering: false } };
}

function sharedFailure(profile, error) {
  if (error.kind !== 'rpc') return { ...failureOf({ message: error.message, code: error.kind }), class: 'transport_error' };
  const text = str(error.rpcText) || rpcErrorText(error);
  if (error.code === AUTH_REQUIRED) return failureOf({ status: 401, code: error.code, message: `${profile.name} isn't signed in. ${profile.signInHelp || text}` });
  return failureOf({ code: error.code, message: text });
}

/**
 * @param {object} deps
 * @param {string}   deps.sessionId            Crow's session.
 * @param {object}   deps.profile              acp-profile.mjs.
 * @param {Function} deps.emit                 One envelope per event.
 * @param {object}  [deps.clock]
 * @param {object}  [deps.limits]
 * @param {Function} [deps.onRequestCancelled] `(requestId) => void`.
 * @param {Function} [deps.onCompacted]        `() => void`.
 * @param {Function} [deps.onMode]             `(modeId) => void`: the agent changed its mode, or confirms a change.
 * @param {Function} [deps.onConfigOptions]    `(list) => void`.
 * @param {Function} [deps.onSelfTurnEnded]    `() => void`: a turn the agent started by itself is over.
 * @param {Function} [deps.log]
 * @param {Function} [deps.saveImage]          `({data}) => ref | null`: keeps an image the agent read (image-files.mjs).
 * @param {boolean} [deps.imported]            Replayed turns: each opens at its final status and carries `imported`, and no text is streamed.
 */
export function createAcpTranslator(deps) {
  const {
    sessionId, profile, emit, clock = realClock, limits = {}, onRequestCancelled = () => {}, onCompacted = () => {}, onMode = () => {},
    onConfigOptions = () => {}, onSelfTurnEnded = () => {}, log = () => {}, saveImage = () => null, imported = false,
  } = deps;
  const { name: agentName } = profile;
  const ids = acpIds(profile.id);
  const maxOutput = limits.maxToolOutputTextBytes || MAX_TOOL_OUTPUT_TEXT_BYTES;
  const maxResult = limits.maxToolResultBytes || MAX_TOOL_RESULT_BYTES;
  const maxItem = limits.maxToolItemBytes || MAX_TOOL_ITEM_BYTES;
  // A call's input and its output have to fit in one row together.
  const maxInput = Math.min(limits.maxToolInputBytes || MAX_TOOL_INPUT_BYTES, Math.max(1024, maxItem - maxOutput - 8192));

  let runnerSeq = 0;
  let root = null;
  let cwd = null;
  let model = null;
  let permissionMode = null;
  let lastStarted = null;
  let started = null;
  let lastContext = null;
  /** What the session cost so far, in dollars. ACP gives only the sum. Null: not known. */
  let cost = null;
  /**
   * The open turn: {id, native, blocks, message, startedMs, items, costBefore, interruptRequested, declined, status, usage, lastChunk, declinedLast,
   * self: {timer, lastMs} for one the agent started by itself}.
   */
  let turn = null;
  let last = null;
  /** item id → {snap, meta, emitted}, for rows that can still change. */
  const items = new Map();
  /** Ids of rows that ended with an earlier turn. */
  const ended = new Set();
  const seenEvents = new Set();
  /** item id → {stream, buffer, timer} */
  const coalescing = new Map();
  /** session → {key, itemId}: the text block being written there. */
  const streams = new Map();
  /** subagent session → {session, parent, itemId, turnId, blocks, held} */
  const children = new Map();
  /** session nobody has claimed → its updates */
  const unclaimed = new Map();
  /** Updates of a subagent were dropped since the last turn ended. */
  let leftOut = false;
  /** request id → {req, itemId} */
  const requests = new Map();
  const usedRequests = new Set();
  let requestStart = '';
  let selfTurns = 0;
  /** item id → its task, for each call that went on after its turn and still runs. */
  const tasks = new Map();
  let gone = false;

  function remember(set, id) {
    set.add(id);
    if (set.size > MAX_REMEMBERED) set.delete(set.values().next().value);
  }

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

  // --- Rows ---

  function put(rec, changes = {}) {
    Object.assign(rec.snap, changes);
    const snap = Object.fromEntries(Object.entries(rec.snap).filter(([, v]) => v !== undefined));
    const json = JSON.stringify(snap);
    if (json === rec.emitted) return;
    rec.emitted = json;
    stamp('item.upserted', snap);
  }

  function newItem(snap, meta = {}) {
    const rec = { snap, meta, emitted: null };
    items.set(snap.item_id, rec);
    if (turn && snap.turn_id === turn.id) turn.items.add(snap.item_id);
    return rec;
  }

  function finish(rec, status, changes = {}) {
    flushItem(rec.snap.item_id);
    put(rec, { status, completed_at: nowIso(), ...changes });
    settle(rec);
  }

  /** Forget a row nothing will change again: one that ended outside the open turn. */
  function settle(rec) {
    const id = rec.snap.item_id;
    if (!FINAL_ITEM.has(rec.snap.status) || (turn && turn.items.has(id))) return;
    items.delete(id);
    coalescing.delete(id);
    remember(ended, id);
  }

  function withResult(rec, changes, structured) {
    const room = Math.max(0, Math.min(maxResult, maxItem - wireBytes({ ...rec.snap, ...changes, result: undefined, result_truncated: true })));
    let capped = capToolResult(structured, room);
    // What JSON escapes on the wire counts too.
    const over = capped.input === undefined ? 0 : wireBytes(capped.input) - room;
    if (over > 0) capped = capToolResult(structured, Math.max(0, room - over));
    changes.result = capped.input;
    changes.result_truncated = capped.truncated || undefined;
  }

  // --- Where an update lands ---

  /** `{session, child, turnId, parentItemId}`, or null for a session with no place yet. */
  function contextOf(session) {
    const now = turn || last;
    if (session === root) return { session, child: null, turnId: now ? now.id : null, parentItemId: undefined };
    const child = children.get(session);
    if (!child || !child.itemId) return null;
    return { session, child, turnId: turn ? turn.id : child.turnId, parentItemId: child.itemId };
  }

  function row(ctx, itemId, kind) {
    return items.get(itemId) || newItem({
      item_id: itemId, turn_id: ctx.turnId, parent_item_id: ctx.parentItemId, kind, status: 'running', started_at: nowIso(),
    }, { session: ctx.session });
  }

  // --- Text and reasoning ---

  function flushItem(itemId) {
    const c = coalescing.get(itemId);
    if (!c) return;
    if (c.timer) { clock.clearTimeout(c.timer); c.timer = null; }
    const rec = items.get(itemId);
    const text = c.buffer;
    c.buffer = '';
    if (!text || !rec || imported) return;
    if (!turn) {
      // Nothing will say that text outside a turn ended, so it goes out whole.
      put(rec, { status: 'completed', completed_at: nowIso() });
      return;
    }
    const payload = { item_id: itemId, turn_id: rec.snap.turn_id, stream: c.stream, text };
    if (rec.snap.parent_item_id) payload.parent_item_id = rec.snap.parent_item_id;
    // A delta changes the reader's text, so the next snapshot must go out.
    rec.emitted = null;
    stamp('item.delta', payload);
  }

  function flushAll() { for (const id of Array.from(coalescing.keys())) flushItem(id); }

  /** The session's text block ends: a call began, another block did, or the turn ended. */
  function endStream(session, status = 'completed') {
    const s = streams.get(session);
    if (!s) return;
    streams.delete(session);
    const rec = items.get(s.itemId);
    if (rec && !FINAL_ITEM.has(rec.snap.status)) finish(rec, status);
    else if (rec) { flushItem(s.itemId); settle(rec); }
  }

  function chunk(ctx, update, kind) {
    const text = contentText(update.content);
    if (!text) return;
    const mid = str(profile.messageId ? profile.messageId(update) : update.messageId);
    const key = `${kind}:${mid}`;
    const current = streams.get(ctx.session);
    let itemId = current && current.key === key ? current.itemId : null;
    if (!itemId) {
      endStream(ctx.session);
      if (mid) {
        itemId = ids.message(ctx.session, mid, kind);
        // A repeat of a message an earlier turn finished.
        if (ended.has(itemId)) return;
      } else {
        const place = ctx.child || turn || last;
        place.blocks += 1;
        itemId = ids.block(ctx.session, ctx.child ? 'subagent' : place.native, kind, place.blocks);
      }
      streams.set(ctx.session, { key, itemId });
    }
    const rec = row(ctx, itemId, kind === 'text' ? 'assistant_message' : 'reasoning');
    // The same message goes on after a call.
    if (FINAL_ITEM.has(rec.snap.status) && turn) Object.assign(rec.snap, { status: 'running', completed_at: undefined });
    rec.snap.text = (rec.snap.text || '') + text;
    if (turn) { turn.declinedLast = false; turn.lastChunk = kind === 'text' && !ctx.child ? text : ''; }
    let c = coalescing.get(itemId);
    if (!c) { c = { stream: kind === 'text' ? 'text' : 'thinking', buffer: '', timer: null }; coalescing.set(itemId, c); }
    c.buffer += text;
    if (!c.timer) c.timer = clock.setTimeout(() => { c.timer = null; flushItem(itemId); }, COALESCE_MS);
  }

  // --- Tool calls ---

  /** A tool call's update: it adds to what is known of the call, and replaces what it names. */
  function toolCall(ctx, update, { created = false } = {}) {
    const callId = str(update.toolCallId);
    if (!callId) return null;
    const itemId = ids.item(ctx.session, callId);
    if (!items.has(itemId) && ended.has(itemId)) return null;
    const known = items.get(itemId);
    const ends = update.status === 'completed' || update.status === 'failed';
    // A repeat, or an update that was overtaken: the call has ended.
    if (known && FINAL_ITEM.has(known.snap.status) && (created || (update.status && !ends))) return known;
    if (!known) {
      endStream(ctx.session);
      if (turn) { turn.declinedLast = false; turn.lastChunk = ''; }
    }
    const rec = row(ctx, itemId, 'tool_call');
    const call = rec.meta.call || (rec.meta.call = { _meta: {} });
    for (const [key, value] of Object.entries(update)) {
      if (value == null || key === 'sessionUpdate') continue;
      if (key === '_meta') Object.assign(call._meta, value); else call[key] = value;
    }
    const read = readToolCall(profile, call);
    const input = { ...read.input };
    if (str(input.file_path) && cwd && !isAbsolute(input.file_path)) input.file_path = join(cwd, input.file_path);
    const capped = capToolInput(input, maxInput);
    const changes = { tool_name: read.name, tool_kind: read.kind, input: capped.input, input_truncated: capped.truncated || undefined };
    rec.meta.output = read.output;
    rec.meta.exitCode = read.exitCode;
    if (read.diffs.length) putFiles(ctx, rec, read.diffs, changes); else put(rec, changes);
    if (call.status === 'completed' || call.status === 'failed') endCall(rec, call.status);
    return rec;
  }

  function outputOf(rec) {
    const out = capOutputText(rec.meta.output || '', maxOutput);
    return { output_text: out.text, output_truncated: out.truncated || undefined };
  }

  /** A call and its other files end, and the subagent and the task it started with it. What it printed goes out now. */
  function endCall(rec, wanted) {
    let status = wanted;
    const { exitCode } = rec.meta;
    const own = rec.snap.parent_item_id === undefined;
    if (status === 'completed' && exitCode) status = 'failed';
    if (status === 'failed' && rec.meta.declined) status = 'cancelled';
    else if (status === 'failed' && own && turn && turn.interruptRequested) status = 'interrupted';
    // One still waiting for its answer never ran, also when its end comes twice.
    if (status === 'interrupted' && ['waiting', 'cancelled'].includes(rec.snap.status)) status = 'cancelled';
    const files = filesOf(rec);
    const changes = outputOf(rec);
    if (status !== 'interrupted') changes.is_error = status !== 'completed';
    if (status === 'completed' && rec.snap.tool_kind === 'file_read' && rec.meta.call && Array.isArray(rec.meta.call.content)) {
      changes.images = imageRefs(rec.meta.call.content
        .filter((c) => isRecord(c) && c.type === 'content' && isRecord(c.content) && c.content.type === 'image')
        .map((c) => saveImage({ data: c.content.data })));
    }
    if (rec.snap.tool_kind === 'command') {
      // An agent can give an exit code of 0 for one that still ran.
      if (status === 'interrupted') withResult(rec, changes, { type: 'command', stdout: changes.output_text, stderr: '', interrupted: true });
      else if (exitCode !== undefined) withResult(rec, changes, { type: 'command', exit_code: exitCode });
    }
    for (const child of children.values()) if (child.itemId === rec.snap.item_id) endChild(child, status === 'completed' ? 'completed' : 'interrupted');
    finish(rec, status, changes);
    endTask(rec.snap.item_id, TASK_STATUS[status]);
    for (const r of files) if (!FINAL_ITEM.has(r.snap.status)) finish(r, status, status === 'interrupted' ? {} : { is_error: status !== 'completed' });
  }

  function filesOf(rec) {
    const out = [];
    for (let n = 1; n <= (rec.meta.files || 0); n += 1) { const r = items.get(`${rec.snap.item_id}#${n}`); if (r) out.push(r); }
    return out;
  }

  /** A call's diffs: one row per file, the first the call's own. */
  function putFiles(ctx, rec, diffs, changes) {
    diffs.forEach((diff, n) => {
      const path = isAbsolute(diff.path) || !cwd ? diff.path : join(cwd, diff.path);
      const created = diff.oldText == null;
      const kind = created ? 'add' : 'update';
      let r = rec;
      if (n > 0) {
        r = row({ ...ctx, turnId: rec.snap.turn_id }, `${rec.snap.item_id}#${n}`, 'tool_call');
        rec.meta.files = Math.max(rec.meta.files || 0, n);
      }
      const out = n > 0 ? { tool_name: changes.tool_name, tool_kind: 'file_change', input: { file_path: path, kind } }
        : { ...changes, tool_kind: 'file_change', input: { ...changes.input, file_path: path, kind } };
      const hunks = textDiffHunks(str(diff.oldText), str(diff.newText));
      const result = { type: 'file_change', change: created ? 'create' : 'update', file_path: path, hunks: hunks || [] };
      if (!hunks) result.diff_unavailable = true;
      withResult(r, out, result);
      put(r, out);
    });
  }

  // --- Subagents ---

  function childOf(session, parent) {
    let child = children.get(session);
    if (!child) {
      child = { session, parent: parent || root, itemId: null, turnId: null, blocks: 0, held: unclaimed.get(session) || [] };
      unclaimed.delete(session);
      children.set(session, child);
      for (const c of children.values()) {
        if (children.size <= MAX_KEPT_SESSIONS) break;
        if (c !== child && !(c.itemId && items.has(c.itemId))) dropChild(c);
      }
    }
    return child;
  }

  function dropChild(child) {
    if (child.held.length) { leftOut = true; log(`acp: dropped ${child.held.length} updates of ${agentName}'s session ${child.session}: nothing says which call started it`); }
    children.delete(child.session);
    streams.delete(child.session);
  }

  function dropUnclaimed(session) {
    leftOut = true;
    log(`acp: dropped ${unclaimed.get(session).length} updates of ${agentName}'s session ${session}: nothing says whose it is`);
    unclaimed.delete(session);
  }

  /** At a turn's end: what still has no place is dropped, and the view says so. */
  function dropUnplaced() {
    for (const child of Array.from(children.values())) if (!child.itemId) dropChild(child);
    for (const session of Array.from(unclaimed.keys())) dropUnclaimed(session);
    if (leftOut) notice('warning', LEFT_OUT_CODE, `Some of what ${agentName}'s subagents did isn't shown: ${agentName} didn't say in time which call started them.`);
    leftOut = false;
  }

  /** The call is known: the subagent's updates go under it, those that waited first. */
  function link(child, itemId) {
    const rec = items.get(itemId);
    if (child.itemId || (!rec && !ended.has(itemId))) return;
    child.itemId = itemId;
    child.turnId = rec ? rec.snap.turn_id : (turn || last).id;
    if (rec) rec.meta.child = child.session;
    for (const [update, params] of child.held.splice(0)) apply(child.session, update, params);
  }

  /** The one call that can have started it: a subagent's, running, with no session of its own yet. For an agent whose calls return at once, one that is over too. */
  function onlyCall(child) {
    const calls = Array.from(items.values()).filter((r) => r.snap.tool_kind === 'task' && r.meta.session === child.parent && !r.meta.child
      && (profile.subagentCallsReturn ? r.snap.status !== 'cancelled' && turn && r.snap.turn_id === turn.id : !FINAL_ITEM.has(r.snap.status)));
    return calls.length === 1 ? calls[0].snap.item_id : null;
  }

  /** Nothing will say which call started this subagent, so its rows go under one of its own: never under a call that may not be its. */
  function ownCall(child) {
    const itemId = ids.item(child.session, 'subagent');
    const rec = row(contextOf(root), itemId, 'tool_call');
    rec.meta.child = child.session;
    put(rec, { tool_name: 'subagent', tool_kind: 'task', input: { description: `A subagent. ${agentName} doesn't say which call started it.` } });
    finish(rec, 'completed', { is_error: false });
    return itemId;
  }

  function endChild(child, status) {
    endStream(child.session, status);
    for (const r of Array.from(items.values())) {
      if (r.meta.session !== child.session || FINAL_ITEM.has(r.snap.status)) continue;
      if (r.snap.kind === 'tool_call' && r.meta.call) endCall(r, 'interrupted'); else finish(r, status);
    }
  }

  // --- Facts and updates ---

  function fact(f, params) {
    switch (f.type) {
      case 'subagent': {
        if (!str(f.session) || f.session === root) return;
        const said = str(params && params.sessionId);
        const fresh = !children.has(f.session);
        const child = childOf(f.session, str(f.parent) || (said !== f.session ? said : ''));
        if (child.itemId) return;
        const call = str(f.call) ? ids.item(child.parent, f.call) : !fresh ? null : onlyCall(child) || (profile.subagentCallsReturn && turn ? ownCall(child) : null);
        if (call) link(child, call);
        return;
      }
      case 'subagent_ended': {
        const child = children.get(f.session);
        if (child && child.itemId) endChild(child, f.status === 'completed' ? 'completed' : 'interrupted');
        return;
      }
      case 'compacted': compacted(); return;
      case 'notice': notice(['info', 'warning', 'error'].includes(f.level) ? f.level : 'info', f.code, f.text, { data: f.data }); return;
      case 'context': context(f.used, f.window); return;
      default:
    }
  }

  function compacted() {
    lastContext = null;
    notice('info', 'compacted', `${agentName} compacted the conversation to free context.`);
    onCompacted();
  }

  function context(used, window) {
    const c = { used_tokens: count(used) };
    if (count(window)) c.window_tokens = count(window);
    const json = JSON.stringify(c);
    if (json === lastContext) return;
    lastContext = json;
    stamp('usage.updated', turn ? { context: c, turn_id: turn.id } : { context: c });
  }

  /** One notification. What Crow doesn't show is ignored. */
  function event(method, params) {
    const p = isRecord(params) ? params : {};
    const eventId = profile.eventId ? str(profile.eventId(p)) : '';
    if (eventId) {
      if (seenEvents.has(eventId)) return;
      remember(seenEvents, eventId);
    }
    const update = method === 'session/update' && isRecord(p.update) && str(p.sessionId) ? p.update : null;
    const session = update && ((profile.sessionOf && str(profile.sessionOf(p))) || p.sessionId);
    if (update && startsWork(session, update)) openSelfTurn();
    for (const f of (profile.read && profile.read(method, p)) || []) fact(f, p);
    if (update) apply(session, update, p);
    if (update && turn && turn.self) watchSelfTurn();
  }

  function apply(session, update, params) {
    const ctx = contextOf(session);
    if (!ctx) {
      const child = children.get(session);
      const held = child ? child.held : unclaimed.get(session) || [];
      if (!child && !unclaimed.has(session)) {
        if (unclaimed.size >= MAX_KEPT_SESSIONS) dropUnclaimed(unclaimed.keys().next().value);
        unclaimed.set(session, held);
      }
      if (held.length < MAX_HELD_EVENTS) held.push([update, params]);
      else if (held.length === MAX_HELD_EVENTS) { held.push([{}, params]); leftOut = true; log(`acp: ${agentName}'s session ${session} has no place yet, and more than ${MAX_HELD_EVENTS} updates: the rest are dropped`); }
      return;
    }
    const kind = update.sessionUpdate;
    // Before the first turn there is nothing a row could belong to.
    if (!ctx.turnId && ['agent_message_chunk', 'agent_thought_chunk', 'tool_call', 'tool_call_update', 'plan'].includes(kind)) return;
    switch (kind) {
      case 'agent_message_chunk': chunk(ctx, update, 'text'); return;
      case 'agent_thought_chunk': chunk(ctx, update, 'reasoning'); return;
      case 'tool_call': toolCall(ctx, update, { created: true }); return;
      case 'tool_call_update': toolCall(ctx, update); return;
      default:
    }
    // The rest is about the session, and a subagent's isn't Crow's.
    if (ctx.child) return;
    switch (kind) {
      case 'plan': plan(ctx, update.entries); return;
      case 'usage_update':
        context(update.used, update.size);
        if (isRecord(update.cost) && update.cost.currency === 'USD' && Number.isFinite(update.cost.amount)) cost = update.cost.amount;
        return;
      case 'current_mode_update': onMode(str(update.currentModeId)); return;
      case 'config_option_update': onConfigOptions(update.configOptions); return;
      case 'notice':
        notice(['warning', 'error'].includes(update.severity) ? update.severity : 'info', 'agent_notice', [str(update.title), str(update.description)].filter(Boolean).join(': '));
        return;
      case 'compaction_update':
        // The same one can be updated again after it is done.
        if (update.status === 'completed') { if (!seenEvents.has(`compaction:${update.compactionId}`)) { remember(seenEvents, `compaction:${update.compactionId}`); compacted(); } }
        else if (update.status === 'failed') notice('warning', 'compact_failed', `${agentName} couldn't compact the conversation: ${str(update.error) || 'it failed'}`);
        return;
      default:
    }
  }

  function plan(ctx, entries) {
    const todos = (Array.isArray(entries) ? entries : []).filter((e) => isRecord(e) && str(e.content))
      .map((e) => ({ content: e.content, status: ['in_progress', 'completed'].includes(e.status) ? e.status : 'pending' }));
    const itemId = ids.todoList(ctx.session, (turn || last).native);
    if (!items.has(itemId) && ended.has(itemId)) return;
    const rec = row(ctx, itemId, 'todo_list');
    const done = todos.length > 0 && todos.every((t) => t.status === 'completed');
    put(rec, { todos, status: done ? 'completed' : 'running', completed_at: done ? rec.snap.completed_at || nowIso() : undefined });
  }

  // --- Turns ---

  function openTurn(message, native, status = 'running') {
    if (turn && turn.self) endSelfTurn(false);
    const id = ids.turn(native);
    for (const session of Array.from(streams.keys())) endStream(session);
    turn = {
      id, native, blocks: 0, message, startedMs: clock.now(), items: new Set(), costBefore: cost, interruptRequested: false, declined: false, status,
      usage: null, lastChunk: '', declinedLast: false, self: null,
    };
    last = turn;
    const payload = { turn_id: id, status };
    if (message) {
      message.turnId = id;
      put(userItem(message), { turn_id: id, status: 'completed', completed_at: nowIso(), delivery: message.delivery });
      turn.items.add(message.itemId);
      message.text = undefined;
      message.images = undefined;
      payload.user_item_id = message.itemId;
    }
    if (imported) payload.imported = true;
    stamp('turn.started', payload);
  }

  /** One of these comes with no prompt open: the agent began something. More of a row that is over, or how a call that went on ended, isn't that. */
  function startsWork(session, update) {
    if (turn || imported || !profile.startsTurns || !root) return false;
    const kind = { agent_message_chunk: 'text', agent_thought_chunk: 'reasoning' }[update.sessionUpdate];
    if (kind) {
      const mid = str(profile.messageId ? profile.messageId(update) : update.messageId);
      return !!contentText(update.content) && !(mid && ended.has(ids.message(session, mid, kind)));
    }
    if (update.sessionUpdate !== 'tool_call' && update.sessionUpdate !== 'tool_call_update') return false;
    const itemId = str(update.toolCallId) && ids.item(session, update.toolCallId);
    return !!itemId && !items.has(itemId) && !ended.has(itemId);
  }

  function openSelfTurn() {
    selfTurns += 1;
    openTurn(null, `${requestStart}-self${selfTurns}`);
    turn.self = { timer: null, lastMs: clock.now() };
    watchSelfTurn();
  }

  /** What the profile makes of an `end_turn`, or of an agent that went quiet. */
  function endingOf() { return (turn && profile.turnEnd && profile.turnEnd({ lastChunk: turn.lastChunk, declined: turn.declinedLast })) || {}; }

  function watchSelfTurn() {
    const { self } = turn;
    self.lastMs = clock.now();
    waitForQuiet();
  }

  function waitForQuiet() {
    const { self, interruptRequested } = turn;
    if (self.timer) clock.clearTimeout(self.timer);
    const ending = endingOf();
    const stopped = interruptRequested || ending.failure || ending.declined;
    self.timer = clock.setTimeout(() => { self.timer = null; if (turn && turn.self === self) selfTurnQuiet(); }, stopped ? SELF_TURN_STOPPED_MS : SELF_TURN_QUIET_MS);
  }

  function selfTurnQuiet() {
    const running = Array.from(turn.items).some((id) => { const r = items.get(id); return r && r.snap.kind === 'tool_call' && !FINAL_ITEM.has(r.snap.status) && !goesOn(r); });
    if (requests.size || running) { waitForQuiet(); return; }
    endSelfTurn();
    onSelfTurnEnded();
  }

  /** @param {boolean} [quiet]  It ends because nothing came. Else because a message has to have its own turn. */
  function endSelfTurn(quiet = true) {
    if (turn.interruptRequested) { closeTurn('interrupted'); return; }
    if (endedOtherwise(endingOf())) return;
    notice('info', SELF_TURN_CODE, `${agentName} started this turn by itself, and doesn't say when such a turn ends. ${quiet ? `It has been quiet for ${Math.round(SELF_TURN_QUIET_MS / 1000)} s with nothing running` : 'A message came'}, so Crow shows it as ended. It may still be working.`);
    closeTurn('completed');
  }

  /** A message goes into the turn the agent started by itself. The turn is the message's from here on, and its answer ends it. */
  function adoptTurn(message) {
    if (turn.self.timer) clock.clearTimeout(turn.self.timer);
    turn.self = null;
    Object.assign(turn, { interruptRequested: false, declined: false, declinedLast: false, lastChunk: '' });
    joined(message);
  }

  /** The turn didn't end the way its stop reason says. */
  function endedOtherwise({ failure, declined }, usage) {
    if (failure) { closeTurn('failed', failure, usage); return true; }
    if (!declined) return false;
    declineEndedTurn();
    closeTurn('interrupted', undefined, usage);
    return true;
  }

  function declineEndedTurn() {
    notice('info', 'turn_ended_by_decline', `${agentName} ends its turn when you decline. It reads your next message as the reason.`);
  }

  /** The call is one that goes on after its turn, and runs now. Nothing does once the process is gone, or in a replay. */
  function goesOn(rec) { return !!(!gone && !imported && profile.leftRunning && rec.meta.call && rec.snap.status === 'running' && profile.leftRunning(rec.meta.call)); }

  /** The turn ends and the call doesn't. */
  function leaveRunning(rec) {
    notice('info', 'left_running', `${agentName} left this running: ${oneLine(str(rec.meta.call.title) || rec.snap.tool_name, 200)}. It can start a turn by itself when that ends.`);
    startTask(rec);
  }

  /** A command is a `shell` task. Anything else waits for its time, as a Monitor does, so the session doesn't read as working beside it. */
  function startTask({ snap }) {
    const command = snap.tool_kind === 'command';
    const task = {
      task_id: snap.item_id, kind: command ? 'shell' : 'monitor', status: 'running',
      // Never a full command line (the contract's rule): a command is its program.
      description: command ? commandProgram(str(snap.input && snap.input.command)) || 'a command' : oneLine(snap.tool_name, 200),
      item_id: snap.item_id, started_at: snap.started_at, is_backgrounded: true,
    };
    tasks.set(snap.item_id, task);
    stamp('task.updated', task);
  }

  function endTask(itemId, status) {
    const task = tasks.get(itemId);
    if (!task) return;
    tasks.delete(itemId);
    stamp('task.updated', { ...task, status, ended_at: nowIso() });
  }

  function closeTurn(status, failure, usage) {
    if (!turn) return;
    const t = turn;
    if (t.self && t.self.timer) clock.clearTimeout(t.self.timer);
    for (const session of Array.from(streams.keys())) endStream(session, status === 'completed' ? 'completed' : 'interrupted');
    flushAll();
    // Nothing the turn asked can be answered now.
    for (const id of Array.from(requests.keys())) cancelRequest(id);
    for (const id of t.items) {
      const rec = items.get(id);
      if (!rec || FINAL_ITEM.has(rec.snap.status) || rec.snap.kind === 'user_message' || rec.snap.kind === 'todo_list') continue;
      if (goesOn(rec)) leaveRunning(rec); else if (rec.meta.call) endCall(rec, 'interrupted'); else finish(rec, status === 'completed' ? 'completed' : 'interrupted');
    }
    dropUnplaced();
    const u = addUsage(t.usage, usage);
    const payload = { turn_id: t.id, status, usage: { total_input_tokens: count(u.input), output_tokens: count(u.output) }, duration_ms: Math.max(0, Math.round((t.self ? t.self.lastMs : clock.now()) - t.startedMs)) };
    if (count(u.read)) payload.usage.cache_read_input_tokens = count(u.read);
    if (count(u.write)) payload.usage.cache_creation_input_tokens = count(u.write);
    if (count(u.reasoning)) payload.usage.reasoning_output_tokens = count(u.reasoning);
    if (failure) payload.failure = failure;
    if (cost !== null && t.costBefore !== null && cost > t.costBefore) payload.cost_usd = cost - t.costBefore;
    if (imported) payload.imported = true;
    turn = null;
    stamp('turn.completed', payload);
    for (const id of t.items) { const rec = items.get(id); if (rec) { if (rec.snap.kind === 'todo_list') { items.delete(id); remember(ended, id); } else settle(rec); } }
  }

  function usageOf(answer) { return profile.usage ? profile.usage(answer) || undefined : undefined; }

  function addUsage(a, b) {
    const sum = { ...NO_USAGE };
    for (const key of Object.keys(sum)) sum[key] = count(a && a[key]) + count(b && b[key]);
    return sum;
  }

  /** A prompt was answered, and the turn goes on under one sent into it. */
  function partAnswered(answer) { if (turn) turn.usage = addUsage(turn.usage, usageOf(answer)); }

  /** The prompt was answered: the turn is over, as the agent's stop reason says. */
  function promptAnswered(answer) {
    if (!turn) return;
    const usage = usageOf(answer);
    const reason = isRecord(answer) ? answer.stopReason : undefined;
    const stopped = (code, message) => closeTurn('failed', { class: 'unknown', message, code }, usage);
    switch (reason) {
      case 'end_turn': if (!endedOtherwise(endingOf(), usage)) closeTurn('completed', undefined, usage); return;
      case 'cancelled':
        if (turn.declined && !turn.interruptRequested) {
          declineEndedTurn();
        } else if (!turn.interruptRequested) notice('warning', 'turn_interrupted', `${agentName} stopped the turn.`);
        closeTurn('interrupted', undefined, usage);
        return;
      case 'max_tokens': stopped(reason, `${agentName} stopped: the model reached its output limit. Send a message to go on.`); return;
      case 'max_turn_requests': stopped(reason, `${agentName} stopped: the turn reached its limit of model requests. Send a message to go on.`); return;
      case 'refusal': stopped(reason, `${agentName} refused to go on. It leaves this message and what followed out of the conversation.`); return;
      default:
        log(`acp: ${agentName} ended a turn with a reason Crow doesn't know: ${oneLine(JSON.stringify(reason) || 'none', 200)}`);
        closeTurn('completed', undefined, usage);
    }
  }

  /** The prompt failed (an AcpError). */
  function promptFailed(error) {
    if (!turn) return;
    if (turn.interruptRequested) { closeTurn('interrupted'); return; }
    closeTurn('failed', (profile.failure && profile.failure(error)) || sharedFailure(profile, error));
  }

  // --- The bridge's side ---

  function sessionStarted({ conversationId, model: m, permissionMode: mode, cwd: dir, harnessVersion, fresh = false, steerable = true }) {
    root = conversationId;
    model = m || null;
    permissionMode = mode || null;
    cwd = dir || null;
    // A session made now has cost nothing. A resumed one's sum is known once the agent names it.
    cost = fresh ? 0 : cost;
    unclaimed.delete(root);
    // JSON-RPC ids start again with each process, and so do the turns it starts by itself.
    requestStart = clock.now().toString(36);
    selfTurns = 0;
    const payload = { conversation_id: root, harness: profile.id, capabilities: steerable ? profile.capabilities : unsteerable(profile.capabilities) };
    if (model) payload.model = model;
    if (permissionMode) payload.permission_mode = permissionMode;
    if (cwd) payload.cwd = cwd;
    if (harnessVersion) payload.harness_version = harnessVersion;
    // A new process on the same session (after a force stop) says nothing new.
    const json = JSON.stringify(payload);
    if (json === lastStarted) return;
    lastStarted = json;
    started = payload;
    if (!imported) stamp('session.started', payload);
  }

  /** The agent takes no steers after all: what the session can do is said again, without them. */
  function steeringOff({ model: m, permissionMode: mode }) {
    if (!started || !started.capabilities.turns.supports_active_steering) return;
    model = m || model;
    permissionMode = mode || permissionMode;
    started = { ...started, ...(model ? { model } : {}), ...(permissionMode ? { permission_mode: permissionMode } : {}), capabilities: unsteerable(profile.capabilities) };
    lastStarted = JSON.stringify(started);
    if (!imported) stamp('session.started', started);
  }

  function userItem(message) {
    return items.get(message.itemId) || newItem({
      item_id: message.itemId, turn_id: ids.turn(message.commandId), kind: 'user_message', status: 'pending', started_at: message.startedAt,
      text: message.text, images: message.images && message.images.length ? message.images : undefined, delivery: message.delivery,
    });
  }

  /** A message Crow sent. One that waits shows at once, pending: in the running turn, else under its own. */
  function userMessage({ commandId, text, images, delivery, wait }) {
    const message = { commandId, itemId: ids.item(root, commandId), text, images, delivery, startedAt: nowIso(), turnId: null };
    if (wait) put(userItem(message), turn ? { turn_id: turn.id } : {});
    return message;
  }

  /** A message never ran: a turn of its own fails at once, naming why. */
  function turnStartFailed(message, why) {
    openTurn(message, message.commandId);
    closeTurn('failed', { class: 'unknown', message: oneLine(redactSecrets(why)) || `${agentName} didn't start the turn.`, code: 'turn_start_failed' });
  }

  function messageCancelled(message) {
    if (message.turnId) return;
    put(userItem(message), { status: 'cancelled', completed_at: nowIso() });
    items.delete(message.itemId);
    if (turn) turn.items.delete(message.itemId);
  }

  /** A steer the agent took: it belongs to the running turn, or to the one that just ended with it. */
  function joined(message) {
    const into = turn || last;
    if (!into || message.turnId) return;
    message.turnId = into.id;
    const rec = userItem(message);
    put(rec, { turn_id: into.id, status: 'completed', completed_at: nowIso() });
    if (turn) turn.items.add(message.itemId); else settle(rec);
  }

  /** A steer the turn ended without: it waits for a turn of its own. */
  function requeued(message) {
    message.delivery = 'queue';
    put(userItem(message), { delivery: 'queue', status: 'pending', turn_id: ids.turn(message.commandId) });
  }

  /** The process is gone. The open turn was cut, so it ends `interrupted`; the bridge says why. */
  function agentGone() {
    gone = true;
    closeTurn('interrupted');
    gone = false;
    for (const id of Array.from(requests.keys())) cancelRequest(id);
    for (const rec of Array.from(items.values())) {
      if (rec.snap.kind === 'user_message') continue;
      if (!FINAL_ITEM.has(rec.snap.status)) { if (rec.meta.call) endCall(rec, 'interrupted'); else finish(rec, 'interrupted'); }
      items.delete(rec.snap.item_id);
    }
    coalescing.clear();
    streams.clear();
    children.clear();
    unclaimed.clear();
  }

  // --- Requests ---

  /** The agent asks (acp-requests.mjs). The call it is about waits, and `request.opened` goes out. */
  function requestOpened(desc) {
    // It asks with no prompt open, so it is at work.
    if (!turn && profile.startsTurns && root && !imported) openSelfTurn();
    const session = contextOf(desc.session) ? desc.session : null;
    // What it is about to do, for the operator to read before they answer.
    const ctx = session ? contextOf(session) : null;
    if (ctx && ctx.turnId && desc.call) toolCall(ctx, desc.call);
    const rec = session && desc.callId ? items.get(ids.item(session, desc.callId)) : null;
    const first = ids.request(desc.session || root, `${requestStart}-${desc.nativeId}`);
    let requestId = first;
    // An agent that uses a JSON-RPC id again asks something new: the first one keeps its answer.
    for (let n = 2; usedRequests.has(requestId); n += 1) requestId = `${first}-${n}`;
    remember(usedRequests, requestId);
    const req = {
      request_id: requestId, turn_id: (rec && rec.snap.turn_id) || (turn && turn.id) || (last && last.id) || ids.turn(`${requestStart}-${desc.nativeId}`),
      kind: desc.kind, status: 'pending', response_capability: { type: 'live', supports_feedback: desc.supportsFeedback === true }, created_at: nowIso(),
    };
    if (rec) req.item_id = rec.snap.item_id;
    const toolName = desc.toolName || (rec && rec.snap.tool_name);
    if (toolName) req.tool_name = toolName;
    if (desc.reason) req.reason = redactSecrets(desc.reason);
    if (desc.command) req.command = desc.command;
    if (desc.cwd) req.cwd = desc.cwd;
    if (desc.offered) req.offered_decisions = [...desc.offered];
    if (desc.questions) req.questions = desc.questions;
    const waits = rec && !FINAL_ITEM.has(rec.snap.status);
    if (waits) for (const r of [rec, ...filesOf(rec)]) put(r, { status: 'waiting' });
    requests.set(requestId, { req, itemId: waits ? rec.snap.item_id : null });
    stamp('request.opened', { ...req });
    return { ...req };
  }

  function requestResolved(requestId, { status, decision, feedback, answers } = {}) {
    const entry = requests.get(requestId);
    if (!entry) return false;
    requests.delete(requestId);
    Object.assign(entry.req, { status, resolved_at: nowIso() }, decision && { decision }, feedback && { feedback }, answers && { answers });
    stamp('request.resolved', { ...entry.req });
    const declined = status === 'resolved' && (decision === 'decline' || decision === 'cancel');
    if (declined && turn) { turn.declined = true; turn.declinedLast = !entry.req.questions; }
    if (turn && turn.self) watchSelfTurn();
    const rec = entry.itemId ? items.get(entry.itemId) : null;
    if (!rec || rec.snap.status !== 'waiting') return true;
    if (declined) rec.meta.declined = true;
    // Another request can hold the same call.
    else if (status === 'resolved' && !Array.from(requests.values()).some((e) => e.itemId === entry.itemId)) {
      for (const r of [rec, ...filesOf(rec)]) if (r.snap.status === 'waiting') put(r, { status: 'running' });
    }
    return true;
  }

  function cancelRequest(requestId) {
    if (requestResolved(requestId, { status: 'cancelled' })) onRequestCancelled(requestId);
  }

  return {
    event, sessionStarted, steeringOff, userMessage, openTurn, closeTurn, promptAnswered, promptFailed, turnStartFailed, messageCancelled, joined, requeued, partAnswered, adoptTurn,
    agentGone, notice, flushAll, requestOpened, requestResolved, cancelRequest,
    /** The operator asked to interrupt the open turn. */
    interruptRequested() { if (!turn) return; turn.interruptRequested = true; if (turn.self) waitForQuiet(); },
    /** What is known of a call, for a request about it: its updates added up. */
    callOf(session, callId) { const rec = items.get(ids.item(session, callId)); return rec ? rec.meta.call || null : null; },
    request(requestId) { const entry = requests.get(requestId); return entry ? { ...entry.req } : null; },
    sessionEnded(reason, exitCode) { stamp('session.ended', Number.isInteger(exitCode) ? { reason, exit_code: exitCode } : { reason }); },
    get openTurnId() { return turn ? turn.id : null; },
    /** The open turn is one the agent started by itself. */
    get selfTurnOpen() { return !!(turn && turn.self); },
    get interruptRequestedNow() { return !!(turn && turn.interruptRequested); },
    get pendingRequestIds() { return Array.from(requests.keys()); },
    get conversationId() { return root; },
    get model() { return model; },
    get permissionMode() { return permissionMode; },
    get hasStarted() { return lastStarted !== null; },
    /** Calls that went on after their turn and still run. ACP's version 1 names no other background work. */
    get liveTasks() { return Array.from(tasks.values()); },
    get waitingMessages() { return 0; },
    /** What the translator still holds, for leak tests. */
    get held() {
      return { items: items.size, coalescing: coalescing.size, streams: streams.size, requests: requests.size, children: children.size, unclaimed: unclaimed.size };
    },
  };
}
