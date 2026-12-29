// An ACP session's earlier turns, for a store that has none (crow#2041).
//
// ACP has no call that lists turns. What it has is `session/load`: the agent
// sends the whole conversation again as updates, then answers. So when an
// import is wanted the bridge opens the session that way and records what
// comes before the answer; otherwise it uses `session/resume`, or drops the
// replay.
//
// A turn begins at each of the operator's messages. ACP doesn't say how a
// replayed turn ended, so it reads as completed unless the profile's `read`
// says otherwise (`turn_ended`), nor when it happened, unless `timeOf` does.
// A message the operator steered in shows as a turn of its own.

import { LEFT_OUT_CODE, contentText, createAcpTranslator } from './acp-events.mjs';
import { MAX_TOOL_OUTPUT_TEXT_BYTES, utf8Prefix, wireBytes } from './runtime-events.mjs';
import { HISTORY_MAX_BYTES, HISTORY_MAX_EVENTS, HISTORY_PARTIAL_CODE } from './runtime-history.mjs';

/** Of the replay, the newest this many bytes are kept. */
export const REPLAY_MAX_BYTES = 4 * HISTORY_MAX_BYTES;

const BRIEF_RE = /<crow-brief>[\s\S]*?<\/crow-brief>\s*/g;
const TURN_STATUS = new Set(['completed', 'interrupted', 'failed']);

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }

/** Crow's brief as a text block of its own. The tags are how an import knows it from the operator's words. */
export function briefBlock(text) { return { type: 'text', text: `<crow-brief>\n${text}\n</crow-brief>` }; }

/** A place for the replay. Over the limit the oldest updates go, and `older` says so. */
export function createReplay({ maxBytes = REPLAY_MAX_BYTES } = {}) {
  const updates = [];
  let first = 0;
  let bytes = 0;
  let older = false;
  return {
    add(method, params) {
      const size = wireBytes(params === undefined ? null : params);
      updates.push([method, params, size]);
      bytes += size;
      while (bytes > maxBytes && first < updates.length) {
        bytes -= updates[first][2];
        updates[first] = null;
        first += 1;
        older = true;
      }
      if (first > 1024) { updates.splice(0, first); first = 0; }
    },
    get updates() { return updates.slice(first).map(([method, params]) => [method, params]); },
    get older() { return older; },
  };
}

/** The replay as turns: `{native, text, images, updates, status}`. What came before the first message is dropped. */
export function replayTurns(profile, sessionId, updates) {
  const turns = [];
  const seen = new Set();
  let open = null; // the user message being read: more of it can follow
  for (const [method, params] of updates) {
    if (!isRecord(params)) continue;
    const eventId = profile.eventId ? str(profile.eventId(params)) : '';
    if (eventId) { if (seen.has(eventId)) continue; seen.add(eventId); }
    const update = method === 'session/update' && params.sessionId === sessionId && isRecord(params.update) ? params.update : null;
    if (update && update.sessionUpdate === 'user_message_chunk') {
      const id = str(profile.messageId ? profile.messageId(update) : update.messageId);
      if (!open || open.id !== id) {
        turns.push({ native: id || `history${turns.length + 1}`, text: '', images: 0, updates: [], status: 'completed', at: null });
        open = { id };
      }
      const turn = turns.at(-1);
      if (isRecord(update.content) && update.content.type === 'image') turn.images += 1; else turn.text += contentText(update.content);
      if (turn.at === null && profile.timeOf) turn.at = profile.timeOf(params);
      continue;
    }
    for (const f of (profile.read && profile.read(method, params)) || []) {
      if (f.type === 'turn_ended' && turns.length && TURN_STATUS.has(f.status)) turns.at(-1).status = f.status;
    }
    if (!turns.length) continue;
    turns.at(-1).updates.push([method, params]);
    // An update of the session's own, not a note beside it, ends the message.
    if (update && /^(agent_|tool_call|plan)/.test(str(update.sessionUpdate))) open = null;
  }
  for (const turn of turns) {
    turn.text = turn.text.replace(BRIEF_RE, '').trim();
    if (turn.images) turn.text = [turn.text, ...Array(turn.images).fill('[image]')].filter(Boolean).join('\n');
  }
  return turns;
}

/** Each row once, in the place it first had and as it ended. */
function settledRows(events) {
  const at = new Map();
  const out = [];
  for (const e of events) {
    if (e.type !== 'item.upserted') { out.push(e); continue; }
    const id = e.payload.item_id;
    if (!at.has(id)) { at.set(id, out.length); out.push(e); } else out[at.get(id)] = { ...out[at.get(id)], payload: e.payload };
  }
  return out;
}

/** The newest of one turn's events: how it began and ended, and as many rows as fit. */
function newestRows(events, maxEvents, maxBytes) {
  const frame = events.filter((e, i) => e.type !== 'item.upserted' || (i === 0 && e.payload.kind === 'user_message'));
  let count = frame.length;
  let bytes = frame.reduce((n, e) => n + wireBytes(e), 0);
  const kept = new Set(frame);
  for (const e of [...events].reverse()) {
    if (kept.has(e)) continue;
    count += 1;
    bytes += wireBytes(e);
    if (count > maxEvents || bytes > maxBytes) break;
    kept.add(e);
  }
  return events.filter((e) => kept.has(e));
}

/**
 * The events to import: the newest whole turns within the limits, with a
 * `history_partial` notice first when older ones were left out. Alone and
 * too long, the newest turn keeps its newest rows.
 *
 * A turn whose subagent rows have no place says so itself, as a live one does.
 *
 * @returns `{events, turnsShown, turnsTotal, partial}`. `partial`: older turns or rows were left out for room. `turnsTotal` is null when the replay itself was cut.
 */
export function translateReplay({
  profile, sessionId, conversationId, cwd, replay, now, limits, log, maxEvents = HISTORY_MAX_EVENTS, maxBytes = HISTORY_MAX_BYTES,
}) {
  const turns = replayTurns(profile, conversationId, replay.updates);
  let time = 0;
  // Times only go forward, and never past now.
  const setTime = (ms) => { if (Number.isFinite(ms) && ms > time) time = Math.min(ms, now); };
  // Before the first time that is known, that one; with none at all, now.
  let firstTime = null;
  for (const t of turns) {
    for (const ms of [t.at, ...(profile.timeOf ? t.updates.map(([, params]) => profile.timeOf(params)) : [])]) if (firstTime === null && Number.isFinite(ms) && ms > 0) firstTime = ms;
    if (firstTime !== null) break;
  }
  setTime(firstTime === null ? now : firstTime);
  let bucket = [];
  const translator = createAcpTranslator({
    profile, sessionId, limits, log, imported: true, emit: (e) => { if (/^(turn|item)\./.test(e.type) || (e.type === 'notice' && e.payload.code === LEFT_OUT_CODE)) bucket.push(e); },
    clock: { now: () => time, setTimeout: () => 0, clearTimeout: () => {} },
  });
  translator.sessionStarted({ conversationId, cwd });
  const read = turns.map((t) => {
    bucket = [];
    setTime(t.at);
    const message = translator.userMessage({ commandId: t.native, text: utf8Prefix(t.text, MAX_TOOL_OUTPUT_TEXT_BYTES), images: [], delivery: 'start', wait: false });
    translator.openTurn(message, t.native, t.status);
    for (const [method, params] of t.updates) {
      if (profile.timeOf) setTime(profile.timeOf(params));
      translator.event(method, params);
    }
    translator.closeTurn(t.status, t.status === 'failed' ? { class: 'unknown', message: `${profile.name} says this turn failed.` } : undefined);
    return { id: bucket.find((e) => e.type === 'turn.started').payload.turn_id, events: settledRows(bucket) };
  });

  // Room for the notice.
  const eventRoom = Math.max(4, maxEvents - 1);
  const byteRoom = Math.max(1, maxBytes - 2048);
  const kept = [];
  let count = 0;
  let bytes = 0;
  let cut = false;
  for (const t of read.reverse()) {
    const size = t.events.reduce((n, e) => n + wireBytes(e), 0);
    if (count + t.events.length > eventRoom || bytes + size > byteRoom) {
      if (!kept.length) { kept.push({ ...t, events: newestRows(t.events, eventRoom, byteRoom) }); cut = true; }
      break;
    }
    count += t.events.length;
    bytes += size;
    kept.unshift(t);
  }
  const partial = cut || replay.older || kept.length < read.length;
  const shown = new Set(kept.map((t) => t.id));
  // A row of a turn that was left out would have no place.
  const events = kept.flatMap((t) => t.events).filter((e) => shown.has(e.payload.turn_id));
  const turnsTotal = replay.older ? null : read.length;
  if (partial) {
    events.unshift({
      v: 1, session_id: sessionId, runner_seq: 0, at: events.length ? events[0].at : new Date(now).toISOString(), type: 'notice',
      payload: {
        level: 'info', code: HISTORY_PARTIAL_CODE, text: `Earlier turns are in ${profile.name}'s history only.`,
        data: { turns_shown: kept.length, ...(turnsTotal === null ? {} : { turns_total: turnsTotal }) },
      },
    });
  }
  events.forEach((e, i) => { e.runner_seq = i + 1; });
  return { events, turnsShown: kept.length, turnsTotal, partial };
}
