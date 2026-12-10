// A conversation's earlier turns, read back from Claude Code's transcript
// (crow#1686).
//
// A session switched from the terminal to the SDK runtime keeps its
// conversation: the runner resumes it by id, so Claude remembers every turn.
// But the SDK view draws only the event stream, and the store holds only what
// runners emitted. So when crowd starts a runner with `import_history` (its
// store holds no items for the session yet), the runner reads the earlier
// turns from the transcript and emits them, through the same translator as
// live frames (`createRuntimeTranslator` with `imported`), before anything
// live. The view then draws them as it draws any finished turn.
//
// The transcript, read here, rather than the SDK's `getSessionMessages`: that
// returns what Claude Code loads into context, which after a compaction is
// the summary and what followed it. The operator's history runs across
// compactions, so this walks the chain from the newest record back, crosses
// each compaction boundary to the record before it (`logicalParentUuid`), and
// keeps every record where it happened.
//
// Bounded: the newest turns that fit in HISTORY_MAX_EVENTS events and
// HISTORY_MAX_BYTES bytes. Older turns stay in the transcript only, and a
// notice (`history_partial`) says so. Subagents' own transcripts aren't read:
// a subagent's Task row shows, its thread holds its prompt and result only.
//
// Only Node built-ins, like runtime-events.mjs.

import { createHash } from 'node:crypto';
import fs from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import {
  MAX_TOOL_OUTPUT_TEXT_BYTES, createRuntimeTranslator, utf8Prefix, wireBytes,
} from './runtime-events.mjs';

/**
 * At most this many events per import: three quarters of the 2,000 events
 * crowd's store keeps of a session however old (`AgentEventRetention
 * .standard`), so the first live turns don't push the import out of the log.
 */
export const HISTORY_MAX_EVENTS = 1_500;
/** And at most this many bytes of them, as crowd writes them (`wireBytes`). */
export const HISTORY_MAX_BYTES = 16 * 1024 * 1024;

/** The notice that says older turns were left out. */
export const HISTORY_PARTIAL_CODE = 'history_partial';
export const HISTORY_PARTIAL_TEXT = 'Earlier turns are in the transcript only.';

/**
 * The code of the error, and of the runner's notice, when a transcript holds
 * Claude's messages but reads as no turns: Claude Code changed its format.
 */
export const TRANSCRIPT_FORMAT_CODE = 'transcript_format';

const IMAGE_MEDIA_TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);
const CONVERSATION_ID = /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/;

// --- Finding the transcript ---

/** Claude Code's config folder: `$CLAUDE_CONFIG_DIR` (an account's own), else `~/.claude`. */
export function claudeConfigDir(env = {}, home = homedir()) {
  const dir = typeof env.CLAUDE_CONFIG_DIR === 'string' ? env.CLAUDE_CONFIG_DIR.trim() : '';
  return dir || join(home, '.claude');
}

/** The folder Claude Code keeps a working directory's transcripts in: every character but A-Z, a-z and 0-9 is `-`. */
export function projectDirName(cwd) {
  return String(cwd).replace(/[^A-Za-z0-9]/g, '-');
}

/**
 * The transcript of `conversationId`, or null: `<config>/projects/<cwd's
 * folder>/<id>.jsonl`, else the first project folder that holds `<id>.jsonl`
 * (Claude Code shortens a long folder name, and a worktree may have moved).
 */
export function findTranscript({ conversationId, cwd, env = {}, home = homedir(), fsImpl = fs }) {
  if (typeof conversationId !== 'string' || !CONVERSATION_ID.test(conversationId)) return null;
  const projects = join(claudeConfigDir(env, home), 'projects');
  const name = `${conversationId}.jsonl`;
  const isFile = (p) => { try { return fsImpl.statSync(p).isFile(); } catch (_) { return false; } };
  if (typeof cwd === 'string' && cwd) {
    const direct = join(projects, projectDirName(cwd), name);
    if (isFile(direct)) return direct;
  }
  let dirs;
  try { dirs = fsImpl.readdirSync(projects, { withFileTypes: true }); } catch (_) { return null; }
  for (const d of dirs) {
    if (!d.isDirectory()) continue;
    const p = join(projects, d.name, name);
    if (isFile(p)) return p;
  }
  return null;
}

// --- Reading the chain ---

function blocksOf(message) {
  const content = message && message.content;
  if (typeof content === 'string') return [{ type: 'text', text: content }];
  return Array.isArray(content) ? content.filter((b) => b && typeof b === 'object') : [];
}

function tagText(text, tag) {
  const m = new RegExp(`<${tag}>([\\s\\S]*?)</${tag}>`).exec(text);
  return m ? m[1].trim() : null;
}

/** An operator's prompt as the composer would have sent it: a slash command as `/name args`, a shell escape as `! command`. */
function promptText(text) {
  const command = tagText(text, 'command-name');
  if (command) {
    const args = tagText(text, 'command-args');
    return args ? `${command} ${args}` : command;
  }
  const bash = tagText(text, 'bash-input');
  if (bash !== null && text.trim().startsWith('<bash-input>')) return `! ${bash}`;
  return text;
}

/** What a base64 image block is, as a user item lists it: never the bytes. */
function imageRef(block) {
  const src = block.source && typeof block.source === 'object' ? block.source : null;
  if (!src || src.type !== 'base64' || !IMAGE_MEDIA_TYPES.has(src.media_type) || typeof src.data !== 'string') return null;
  const bytes = Buffer.from(src.data, 'base64');
  return { media_type: src.media_type, byte_length: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') };
}

/** A queued message's text and images: a string, or content blocks. */
function queuedContent(prompt) {
  return typeof prompt === 'string' ? [{ type: 'text', text: prompt }] : blocksOf({ content: prompt });
}

/**
 * What a message Claude Code queued during a turn is, once delivered in it:
 * `settle`, a background task's notification (it settles the task's row);
 * `steer`, the operator's message, which Claude took in mid-turn; else
 * `skip` (another agent's message, context).
 */
function queuedRole(a) {
  if (!a || a.type !== 'queued_command' || a.isMeta === true) return 'skip';
  const origin = a.origin && typeof a.origin === 'object' ? a.origin.kind : a.origin;
  const blocks = queuedContent(a.prompt);
  const text = blocks.filter((b) => b.type === 'text' && typeof b.text === 'string').map((b) => b.text).join('\n').trim();
  if (a.commandMode === 'task-notification' || origin === 'task-notification' || text.startsWith('<task-notification>')) return 'settle';
  if (origin === 'human' || a.commandMode === 'prompt') return text || blocks.some((b) => b.type === 'image') ? 'steer' : 'skip';
  return 'skip';
}

/**
 * What one user record is to the timeline:
 *   `result`        tool results (they finish calls);
 *   `prompt`        the operator's message, which opens a turn;
 *   `notification`  a background task's notification, which opens a turn Claude runs on its own;
 *   `interrupt`     Claude Code's note that the operator stopped the turn;
 *   `skip`          context Claude Code adds (reminders, skills, a compaction's summary, command output).
 */
function userRole(r) {
  if (r.isMeta === true || r.isCompactSummary === true || r.isVisibleInTranscriptOnly === true) return 'skip';
  const blocks = blocksOf(r.message);
  if (blocks.some((b) => b.type === 'tool_result')) return 'result';
  const text = blocks.filter((b) => b.type === 'text' && typeof b.text === 'string').map((b) => b.text).join('\n').trim();
  const images = blocks.some((b) => b.type === 'image');
  if (!text && !images) return 'skip';
  if (text.startsWith('[Request interrupted by user')) return 'interrupt';
  const origin = r.origin && typeof r.origin === 'object' ? r.origin.kind : r.origin;
  if (origin === 'task-notification' || text.startsWith('<task-notification>')) return 'notification';
  if (/^<(local-command-stdout|local-command-stderr|local-command-caveat|bash-stdout|bash-stderr)>/.test(text)) return 'skip';
  return 'prompt';
}

/** What the turn grouping and the window need of one record, without the record itself. */
function slim(r, start, end) {
  const s = {
    uuid: r.uuid, parent: typeof r.parentUuid === 'string' ? r.parentUuid : null,
    type: r.type, side: r.isSidechain === true, start, end, at: Date.parse(r.timestamp),
    role: 'skip', cost: 0,
  };
  if (r.type === 'system') {
    if (r.subtype === 'compact_boundary') {
      s.role = 'compact';
      s.cost = 1;
      if (typeof r.logicalParentUuid === 'string') s.logical = r.logicalParentUuid;
    } else if (r.subtype === 'turn_duration' && typeof r.durationMs === 'number') {
      s.role = 'duration';
      s.durationMs = r.durationMs;
    }
  } else if (r.type === 'assistant') {
    const m = r.message || {};
    s.role = 'assistant';
    s.messageId = typeof m.id === 'string' ? m.id : r.uuid;
    s.apiError = r.isApiErrorMessage === true || (typeof r.error === 'string' && m.model === '<synthetic>');
    s.tools = [];
    if (!s.apiError) {
      for (const b of blocksOf(m)) {
        if (b.type === 'tool_use' && b.id) { s.tools.push(b.id); s.cost += 1; }
        else if ((b.type === 'text' && b.text) || (b.type === 'thinking' && b.thinking)) s.cost += 1;
      }
      if (m.usage && typeof m.usage === 'object') s.usage = m.usage;
    }
  } else if (r.type === 'attachment') {
    s.role = queuedRole(r.attachment);
    if (s.role !== 'skip') s.cost = 1;
  } else if (r.type === 'user') {
    s.role = userRole(r);
    if (s.role === 'result') {
      s.results = blocksOf(r.message).filter((b) => b.type === 'tool_result' && b.tool_use_id).map((b) => b.tool_use_id);
      s.cost = s.results.length;
    }
  }
  return s;
}

/**
 * The conversation's chain, oldest record first, from a transcript's text.
 * It runs back from the newest user or assistant record of the main thread
 * (a rewind leaves its abandoned branch behind), along `parentUuid`, and
 * across a compaction boundary to the record before it. Sidechains (old
 * subagent records) and records off the chain are left out, but for the
 * results of parallel tool calls: each hangs off its own call, and the chain
 * runs on through the last one only.
 */
export function readChain(text) {
  const byUuid = new Map();
  const results = new Map(); // parent uuid → main-thread tool-result records under it
  let leaf = null;
  let start = 0;
  while (start < text.length) {
    let end = text.indexOf('\n', start);
    if (end === -1) end = text.length;
    if (end > start) {
      let r = null;
      try { r = JSON.parse(text.slice(start, end)); } catch (_) { r = null; }
      if (r && typeof r === 'object' && typeof r.uuid === 'string' && r.uuid) {
        const s = slim(r, start, end);
        byUuid.set(s.uuid, s);
        if ((s.type === 'user' || s.type === 'assistant') && !s.side && !r.teamName) leaf = s;
        // The last turn's duration comes after its last message.
        else if (s.role === 'duration' && leaf && s.parent === leaf.uuid) leaf = s;
        if (s.role === 'result' && !s.side && s.parent) {
          if (!results.has(s.parent)) results.set(s.parent, []);
          results.get(s.parent).push(s);
        }
      }
    }
    start = end + 1;
  }
  const chain = [];
  const seen = new Set();
  for (let s = leaf; s && !seen.has(s.uuid);) {
    seen.add(s.uuid);
    chain.push(s);
    const next = s.parent || s.logical || null;
    s = next ? byUuid.get(next) : null;
  }
  chain.reverse();

  // The parallel calls' other results: each goes in after its call's message,
  // where Claude Code wrote it.
  const called = new Set(chain.flatMap((s) => s.tools || []));
  const answered = new Set(chain.flatMap((s) => s.results || []));
  const inserts = new Map(); // chain index → records to put before it
  chain.forEach((s, i) => {
    const extra = (results.get(s.uuid) || []).filter((x) => !seen.has(x.uuid)
      && x.results.some((id) => called.has(id) && !answered.has(id)));
    if (!extra.length) return;
    let at = i + 1;
    while (at < chain.length && chain[at].role === 'assistant' && chain[at].messageId === s.messageId) at += 1;
    for (const x of extra) {
      seen.add(x.uuid);
      for (const id of x.results) answered.add(id);
    }
    inserts.set(at, [...(inserts.get(at) || []), ...extra]);
  });
  if (!inserts.size) return chain;
  const out = [];
  for (let i = 0; i <= chain.length; i++) {
    const extra = inserts.get(i);
    if (extra) out.push(...extra.sort((a, b) => a.start - b.start));
    if (i < chain.length) out.push(chain[i]);
  }
  return out;
}

// --- Turns ---

/**
 * The chain as turns, oldest first. A prompt or a notification opens one;
 * the model's messages, tool results, compaction boundaries and messages
 * delivered mid-turn after it are its records. Each turn knows how it ended: `interrupted` when the operator
 * stopped it (Claude Code's note, or a call left without a result), `failed`
 * when its last model message is an API error, else `completed`.
 */
export function groupTurns(chain) {
  const turns = [];
  let cur = null;
  const open = (opener, anchor) => {
    cur = { opener, anchor, records: [], interrupted: false, durationMs: undefined };
    turns.push(cur);
  };
  for (const s of chain) {
    switch (s.role) {
      case 'prompt': case 'notification':
        open(s, s.uuid);
        break;
      case 'assistant': case 'result': case 'compact': case 'settle': case 'steer':
        // Records before any prompt (a conversation forked mid-turn): a turn of their own.
        if (!cur) open(null, s.uuid);
        cur.records.push(s);
        break;
      case 'interrupt':
        if (cur) cur.interrupted = true;
        break;
      case 'duration':
        if (cur) cur.durationMs = s.durationMs;
        break;
      default:
        break;
    }
  }
  for (const t of turns) {
    const called = new Set();
    const answered = new Set();
    let last = null;
    for (const s of t.records) {
      for (const id of s.tools || []) called.add(id);
      for (const id of s.results || []) answered.add(id);
      if (s.role === 'assistant') last = s;
    }
    const unanswered = [...called].some((id) => !answered.has(id));
    t.status = t.interrupted || unanswered ? 'interrupted' : last && last.apiError ? 'failed' : 'completed';
    t.cost = (t.opener ? 3 : 2) + t.records.reduce((n, s) => n + s.cost, 0);
  }
  return turns;
}

// --- Translating ---

/** The records of `turn` from `from` on, moved back so no model message is split (its block indexes count its earlier records). */
function wholeMessages(turn, from) {
  let start = Math.max(0, Math.min(from, turn.records.length));
  for (;;) {
    const ids = new Set(turn.records.slice(start).filter((s) => s.messageId).map((s) => s.messageId));
    const first = turn.records.findIndex((s) => s.messageId && ids.has(s.messageId));
    if (first === -1 || first >= start) return start;
    start = first;
  }
}

/** Where to cut the newest turn so its opener and its newest records fit in `budget` events. */
function partialFrom(turn, budget) {
  let room = budget - (turn.opener ? 3 : 2);
  let from = turn.records.length;
  while (from > 0 && room - turn.records[from - 1].cost >= 0) {
    from -= 1;
    room -= turn.records[from].cost;
  }
  return wholeMessages(turn, from);
}

function parse(text, s) {
  try { return JSON.parse(text.slice(s.start, s.end)); } catch (_) { return null; }
}

/** An operator's message as a user item holds it: its text, capped like a tool's output, and its images. */
function message(blocks) {
  const words = blocks.filter((b) => b.type === 'text' && typeof b.text === 'string').map((b) => b.text).join('\n');
  return {
    text: utf8Prefix(promptText(words), MAX_TOOL_OUTPUT_TEXT_BYTES),
    images: blocks.filter((b) => b.type === 'image').map(imageRef).filter(Boolean),
  };
}

/** One record as the SDK message the translator reads. */
function sdkMessage(r) {
  if (r.type === 'assistant') {
    const msg = { type: 'assistant', uuid: r.uuid, message: r.message, parent_tool_use_id: null };
    // A synthetic API-error message explains a failure; it isn't a reply.
    if (r.isApiErrorMessage === true || (typeof r.error === 'string' && r.message && r.message.model === '<synthetic>')) {
      msg.error = typeof r.error === 'string' && r.error ? r.error : 'unknown';
    }
    return msg;
  }
  const msg = { type: 'user', uuid: r.uuid, message: r.message, parent_tool_use_id: null };
  if (r.toolUseResult !== undefined) msg.tool_use_result = r.toolUseResult;
  if (typeof r.toolDenialKind === 'string') msg.toolDenialKind = r.toolDenialKind;
  return msg;
}

/** A notification's `<tool-use-id>`, `<status>` and `<summary>`: the translator's `task_notification`. */
function notificationFrame(blocks) {
  const text = blocks.filter((b) => b.type === 'text' && typeof b.text === 'string').map((b) => b.text).join('\n');
  const toolUseId = tagText(text, 'tool-use-id');
  if (!toolUseId) return null;
  const frame = { type: 'system', subtype: 'task_notification', tool_use_id: toolUseId, status: tagText(text, 'status') || 'completed' };
  const summary = tagText(text, 'summary');
  if (summary) frame.summary = summary;
  return frame;
}

/**
 * Translate `turns[first…]` (the first from its record `from`) with one
 * imported translator. Returns each turn's events, and the events that close
 * what the turns left running.
 */
function translateWindow({ sessionId, text, turns, first, from, limits }) {
  let now = 0;
  // Each record's own time; never back (a queued message carries when it was queued).
  const setTime = (ms) => { if (Number.isFinite(ms) && ms > now) now = ms; };
  const clock = { now: () => now, setTimeout: () => 0, clearTimeout: () => {} };
  let bucket = [];
  const translator = createRuntimeTranslator({
    sessionId, emit: (e) => bucket.push(e), clock, limits, imported: true,
  });
  const out = [];
  for (let t = first; t < turns.length; t++) {
    const turn = turns[t];
    bucket = [];
    const opener = turn.opener ? parse(text, turn.opener) : null;
    setTime(turn.opener ? turn.opener.at : (turn.records[0] && turn.records[0].at));
    if (opener && turn.opener.role === 'notification') {
      const frame = notificationFrame(blocksOf(opener.message));
      if (frame) translator.frame(frame);
    }
    const prompt = opener && turn.opener.role === 'prompt' ? message(blocksOf(opener.message)) : {};
    translator.importedTurnStarted({ uuid: turn.anchor, status: turn.status, ...prompt });
    const records = t === first ? turn.records.slice(from) : turn.records;
    const usages = new Map();
    for (const s of records) {
      setTime(s.at);
      if (s.role === 'compact') {
        const r = parse(text, s);
        const meta = (r && r.compactMetadata) || {};
        const data = {};
        if (meta.trigger) data.trigger = meta.trigger;
        if (typeof meta.preTokens === 'number') data.pre_tokens = meta.preTokens;
        if (typeof meta.postTokens === 'number') data.post_tokens = meta.postTokens;
        translator.frame({ type: 'system', subtype: 'compact_boundary', compact_metadata: data });
        continue;
      }
      const r = parse(text, s);
      if (!r) continue;
      if (s.role === 'settle' || s.role === 'steer') {
        const blocks = queuedContent(r.attachment.prompt);
        if (s.role === 'steer') translator.importedMessage({ uuid: s.uuid, ...message(blocks) });
        else {
          const frame = notificationFrame(blocks);
          if (frame) translator.frame(frame);
        }
        continue;
      }
      if (s.usage && s.messageId) usages.set(s.messageId, s.usage);
      translator.frame(sdkMessage(r));
    }
    translator.importedTurnEnded({ status: turn.status, durationMs: turn.durationMs, usages: [...usages.values()] });
    out.push({ turn: t, turnId: bucketTurnId(bucket), events: bucket });
  }
  // A background subagent no notification settled died with the terminal's
  // Claude Code: its row ends interrupted, as after any query's end.
  bucket = [];
  translator.queryEnded({});
  return { turns: out, end: bucket };
}

function bucketTurnId(events) {
  const started = events.find((e) => e.type === 'turn.started');
  return started ? started.payload.turn_id : null;
}

/**
 * The events to import for `turns`: the newest that fit in `maxEvents` and
 * `maxBytes`, with a `history_partial` notice first when older turns, or the
 * start of the oldest one kept, were left out. `runner_seq` counts from 1 in
 * order; the runner numbers them again as it sends them.
 *
 * Returns `{events, turnsShown, turnsTotal, partial}`.
 */
export function translateHistory({
  sessionId, text, turns, limits, maxEvents = HISTORY_MAX_EVENTS, maxBytes = HISTORY_MAX_BYTES,
}) {
  if (!turns.length) return { events: [], turnsShown: 0, turnsTotal: 0, partial: false };
  // One event, and a little room, for the notice.
  const eventBudget = Math.max(1, maxEvents - 1);
  const byteBudget = Math.max(1, maxBytes - 1024);

  // The window, from estimates: whole turns, newest first, while they fit;
  // the newest alone may be cut to its newest records.
  let first = turns.length;
  let from = 0;
  let used = 0;
  for (let t = turns.length - 1; t >= 0; t--) {
    if (used + turns[t].cost <= eventBudget) { used += turns[t].cost; first = t; continue; }
    if (first === turns.length) { first = t; from = partialFrom(turns[t], eventBudget); }
    break;
  }

  // Then exactly: drop the oldest turns while the events are over either
  // budget, and cut a lone turn that is still over shorter.
  let kept;
  let end;
  for (let attempt = 0; ; attempt++) {
    const out = translateWindow({ sessionId, text, turns, first, from, limits });
    kept = out.turns;
    end = out.end;
    const size = (list) => list.reduce((acc, b) => {
      for (const e of b.events) { acc.n += 1; acc.bytes += wireBytes(e); }
      return acc;
    }, { n: end.length, bytes: end.reduce((n, e) => n + wireBytes(e), 0) });
    let total = size(kept);
    while (kept.length > 1 && (total.n > eventBudget || total.bytes > byteBudget)) {
      kept = kept.slice(1);
      total = size(kept);
    }
    if ((total.n <= eventBudget && total.bytes <= byteBudget) || attempt >= 16) break;
    // One turn left, still over: keep the newer half of its records.
    const lone = turns[kept[0].turn];
    const start = kept[0].turn === first ? from : 0;
    const next = wholeMessages(lone, start + Math.max(1, Math.ceil((lone.records.length - start) / 2)));
    if (next <= start) break;
    first = kept[0].turn;
    from = next;
  }

  const keptTurns = new Set(kept.map((b) => b.turnId).filter(Boolean));
  // Events about a turn left out (a background subagent launched there and
  // settled in a kept turn) would land under a turn the store doesn't have.
  // A task list is the exception: the Tasks panel shows the latest wherever
  // it started.
  const inWindow = (e) => {
    if (e.type !== 'item.upserted') return true;
    return e.payload.kind === 'todo_list' || keptTurns.has(e.payload.turn_id);
  };
  const events = [];
  const shownFirst = kept.length ? kept[0].turn : turns.length;
  const partial = shownFirst > 0 || (shownFirst === first && from > 0);
  if (partial) {
    const at = kept.length ? kept[0].events.find((e) => e.at) : null;
    events.push({
      v: 1, session_id: sessionId, runner_seq: 0, at: at ? at.at : new Date(0).toISOString(), type: 'notice',
      payload: {
        level: 'info', code: HISTORY_PARTIAL_CODE, text: HISTORY_PARTIAL_TEXT,
        data: { turns_shown: kept.length, turns_total: turns.length },
      },
    });
  }
  for (const b of kept) for (const e of b.events) if (inWindow(e)) events.push(e);
  for (const e of end) if (inWindow(e)) events.push(e);
  events.forEach((e, i) => { e.runner_seq = i + 1; });
  return { events, turnsShown: kept.length, turnsTotal: turns.length, partial };
}

/**
 * How many of Claude's own messages (main-thread `assistant` records) the
 * transcript holds, by record type alone: no `uuid`, chain or content shape
 * needed. Only read when the walk found no turns.
 */
export function countAssistantMessages(text) {
  let n = 0;
  let start = 0;
  while (start < text.length) {
    let end = text.indexOf('\n', start);
    if (end === -1) end = text.length;
    if (end > start) {
      let r = null;
      try { r = JSON.parse(text.slice(start, end)); } catch (_) { r = null; }
      if (r && typeof r === 'object' && r.type === 'assistant' && r.isSidechain !== true) n += 1;
    }
    start = end + 1;
  }
  return n;
}

/**
 * Read `conversationId`'s transcript and translate its newest turns. Throws
 * when there is no transcript or it can't be read; the runner reports that
 * and starts anyway.
 *
 * Also throws when the transcript holds Claude's messages but the walk read
 * no turn from them. Every main-thread assistant message is a turn's record
 * in the format this reads, so that file is in one it doesn't: Claude Code
 * changed how it writes transcripts. The error's `code` is
 * `transcript_format`, and the runner's notice carries it, where an empty
 * timeline would say nothing.
 *
 * Returns `{events, turnsShown, turnsTotal, partial, path}`.
 */
export function importHistory({
  sessionId, conversationId, cwd, env = {}, home = homedir(), fsImpl = fs, limits,
  maxEvents = HISTORY_MAX_EVENTS, maxBytes = HISTORY_MAX_BYTES,
}) {
  const path = findTranscript({ conversationId, cwd, env, home, fsImpl });
  if (!path) throw new Error(`no transcript of conversation ${conversationId} under ${join(claudeConfigDir(env, home), 'projects')}`);
  const text = fsImpl.readFileSync(path, 'utf8');
  const turns = groupTurns(readChain(text));
  if (!turns.length) {
    const messages = countAssistantMessages(text);
    if (messages) {
      throw Object.assign(
        new Error(`${path} holds ${messages} of Claude's messages but none read as a turn: Claude Code's transcript format may have changed`),
        { code: TRANSCRIPT_FORMAT_CODE });
    }
  }
  return { ...translateHistory({ sessionId, text, turns, limits, maxEvents, maxBytes }), path };
}
