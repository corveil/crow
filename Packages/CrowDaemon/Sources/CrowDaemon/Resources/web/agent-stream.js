'use strict';
// Crow web UI — live SDK session events (crow#1620). No UI of its own: a view
// calls `subscribeAgentEvents(sessionId, handlers)` and renders from what the
// handlers get.
//
// crowd pushes a session's committed events only to the /rpc connections that
// subscribed to it. Each push frame carries its `session_seq` and the
// `prev_session_seq` of the frame before it on this subscription (coalesced
// updates skip numbers on purpose). This module keeps a cursor per session:
//   - a frame at or below the cursor is a duplicate and is dropped;
//   - a frame whose `prev_session_seq` isn't the cursor means one was missed,
//     so it subscribes again from the cursor;
//   - `agent-text-delta` appends to the item it names only when `offset` is
//     the text length it holds, else it subscribes again;
//   - `agent-events-reset` (crowd dropped the subscription) subscribes again,
//     without a cursor when the reason is `too_large`, so crowd sends a
//     snapshot;
//   - when the /rpc socket reopens, every stream subscribes again from its
//     cursor (rpc.js's setWsConnected calls `onAgentStreamsReopened`).
//
// The first subscribe asks for a small page (`max_bytes`), so a slow link
// shows the newest messages soon; the view fetches the rest as it needs it
// (agent-history.js). Only a stream that never opened asks for one, and what
// says so is `cursor == null`. A missing `after_session_seq` doesn't: a
// `too_large` reset sends none either, with a view full of items. A small
// page then would share an item with that view, and so join it, while a call
// that finished in between and sits below the page stayed drawn as running.
//
// Handlers, all optional:
//   onSnapshot(snapshot, stream) — crowd answered with a snapshot: `items` now
//     holds its items, and events continue from `snapshot_session_seq`.
//   onEvent(event, stream) — one event, in order. A text delta arrives here as
//     the `item.upserted` it stands for (`delta: true`), never as a delta.
//   onSync(stream) — the stream is in sync: a subscribe's replay or snapshot,
//     and the frames that arrived while it was in flight, are all applied.
//     Every event before it (`stream.awaiting` is true while they arrive) is
//     catch-up, so a view can hold them and render once here.
//   onReset(reason, stream) — crowd dropped the subscription; it resubscribes.
//   onError(error, stream) — a subscribe failed. The stream tries again on
//     its own, after 1 s, 2 s, 4 s … up to 30 s apart while the socket stays
//     open, and at once when it reopens; `unsubscribe()` stops it. An error
//     crowd marks permanent (`agentStreamErrorIsPermanent`: the session never
//     ran on the SDK runtime, or crowd has no event store) isn't tried again
//     on a timer, only when the socket reopens (crow#1677).

// session id → stream
const agentStreams = new Map();
// How much of items the first page of a session, or of a subagent's thread,
// asks for: a phone's first few screens, in under two seconds at 50 KB/s.
const AGENT_FIRST_PAGE_BYTES = 64 * 1024;
// Waits between retries of a failed subscribe; the last one repeats.
const AGENT_STREAM_RETRY_MS = [1000, 2000, 4000, 8000, 16000, 30000];

function subscribeAgentEvents(sessionId, handlers) {
  const existing = agentStreams.get(sessionId);
  if (existing) existing.closed = true;
  const stream = {
    sessionId,
    handlers: handlers || {},
    cursor: null,
    items: new Map(),
    // A subscribe in flight: frames that beat its answer wait here.
    awaiting: false,
    queue: [],
    generation: 0,
    // Failed subscribes in a row, and the timer of the next try.
    retries: 0,
    retryTimer: null,
    closed: false,
    unsubscribe() { agentStreamClose(stream, true); },
  };
  agentStreams.set(sessionId, stream);
  agentStreamSubscribe(stream, false);
  return stream;
}

function agentStreamClose(stream, tellServer) {
  if (stream.closed) return;
  stream.closed = true;
  agentStreamCancelRetry(stream);
  if (agentStreams.get(stream.sessionId) === stream) agentStreams.delete(stream.sessionId);
  if (tellServer) {
    rpc('agent-events-unsubscribe', { session_id: stream.sessionId }).catch(() => {});
  }
}

function agentStreamCall(stream, name, ...args) {
  const fn = stream.handlers[name];
  if (typeof fn !== 'function') return;
  try { fn(...args, stream); } catch (e) { console.error('agent-stream ' + name, e); }
}

function agentStreamSubscribe(stream, fresh) {
  if (stream.closed) return;
  agentStreamCancelRetry(stream);
  const generation = ++stream.generation;
  stream.awaiting = true;
  stream.queue = [];
  const params = { session_id: stream.sessionId };
  if (!fresh && stream.cursor != null) params.after_session_seq = stream.cursor;
  // Nothing held: a crowd that doesn't know `max_bytes` sends a full page.
  if (stream.cursor == null) params.max_bytes = AGENT_FIRST_PAGE_BYTES;
  rpc('agent-events-subscribe', params).then((result) => {
    if (stream.closed || generation !== stream.generation) return;
    stream.retries = 0;
    agentStreamOpen(stream, result || {});
    stream.awaiting = false;
    const queued = stream.queue;
    stream.queue = [];
    for (const [method, frame] of queued) {
      if (stream.awaiting || stream.closed) break;
      agentStreamApply(stream, method, frame);
    }
    // A queued frame that showed a gap has already subscribed again; that
    // subscribe's answer is the one that syncs.
    if (!stream.awaiting && !stream.closed) agentStreamCall(stream, 'onSync');
  }, (err) => {
    if (stream.closed || generation !== stream.generation) return;
    stream.awaiting = false;
    stream.queue = [];
    agentStreamCall(stream, 'onError', err);
    if (!agentStreamErrorIsPermanent(err)) agentStreamRetryLater(stream, fresh);
  });
}

// crowd answers `data: { retry: false }` when trying the subscribe again
// won't help.
function agentStreamErrorIsPermanent(err) {
  return !!(err && err.data && err.data.retry === false);
}

// A failed subscribe is tried again after a growing wait. A reopened socket,
// a reset or a gap subscribes at once instead, and cancels the wait.
function agentStreamRetryLater(stream, fresh) {
  if (stream.closed) return;
  const delay = AGENT_STREAM_RETRY_MS[Math.min(stream.retries, AGENT_STREAM_RETRY_MS.length - 1)];
  stream.retries += 1;
  const timer = setTimeout(() => {
    if (stream.retryTimer !== timer) return;
    stream.retryTimer = null;
    agentStreamSubscribe(stream, fresh);
  }, delay);
  stream.retryTimer = timer;
}

function agentStreamCancelRetry(stream) {
  if (stream.retryTimer == null) return;
  clearTimeout(stream.retryTimer);
  stream.retryTimer = null;
}

// The subscribe answer: a replay after the cursor up to `high_water`, or a
// snapshot that replaces what the stream held.
function agentStreamOpen(stream, result) {
  if (result.mode === 'snapshot') {
    const snapshot = result.snapshot || {};
    stream.items = new Map();
    for (const row of snapshot.items || []) {
      if (row && row.item && row.item.item_id) stream.items.set(row.item.item_id, row.item);
    }
    stream.cursor = typeof result.high_water === 'number' ? result.high_water : 0;
    agentStreamCall(stream, 'onSnapshot', snapshot);
    return;
  }
  for (const event of result.events || []) {
    if (stream.cursor != null && event.session_seq <= stream.cursor) continue;
    agentStreamEvent(stream, event);
    stream.cursor = event.session_seq;
  }
  if (typeof result.high_water === 'number') {
    stream.cursor = Math.max(stream.cursor == null ? 0 : stream.cursor, result.high_water);
  }
}

// One event into the stream's items, then to the view.
function agentStreamEvent(stream, event) {
  const payload = event.payload || {};
  if (event.type === 'item.upserted' && payload.item_id) {
    stream.items.set(payload.item_id, payload);
  } else if (event.type === 'item.delta' && payload.item_id) {
    const item = stream.items.get(payload.item_id);
    if (item) {
      stream.items.set(payload.item_id, Object.assign({}, item, { text: (item.text || '') + (payload.text || '') }));
    } else {
      // A delta can come before the item's first snapshot; it starts the item.
      stream.items.set(payload.item_id, {
        item_id: payload.item_id, turn_id: payload.turn_id, parent_item_id: payload.parent_item_id,
        kind: payload.stream === 'thinking' ? 'reasoning' : 'assistant_message',
        status: 'running', text: payload.text || '',
      });
    }
  }
  agentStreamCall(stream, 'onEvent', event);
}

// A push frame from rpc.js: `agent-event`, `agent-text-delta` or
// `agent-events-reset`.
function onAgentStreamFrame(method, params) {
  if (!params) return;
  const stream = agentStreams.get(params.session_id);
  if (!stream || stream.closed) return;
  if (stream.awaiting) { stream.queue.push([method, params]); return; }
  agentStreamApply(stream, method, params);
}

function agentStreamApply(stream, method, params) {
  if (method === 'agent-events-reset') {
    agentStreamCall(stream, 'onReset', params.reason);
    agentStreamSubscribe(stream, params.reason === 'too_large');
    return;
  }
  const seq = params.session_seq;
  if (typeof seq !== 'number') return;
  if (stream.cursor != null && seq <= stream.cursor) return;
  if (params.prev_session_seq !== stream.cursor) { agentStreamSubscribe(stream, false); return; }
  if (method === 'agent-event') {
    if (!params.event) return;
    agentStreamEvent(stream, params.event);
  } else if (method === 'agent-text-delta') {
    const item = stream.items.get(params.item_id);
    const text = item ? (item.text || '') : '';
    if (!item || text.length !== params.offset) { agentStreamSubscribe(stream, false); return; }
    const next = Object.assign({}, item, { text: text + (params.text || '') });
    stream.items.set(params.item_id, next);
    agentStreamCall(stream, 'onEvent', {
      session_id: stream.sessionId, session_seq: seq, type: 'item.upserted', payload: next, delta: true,
    });
  } else {
    return;
  }
  stream.cursor = seq;
}

// The /rpc socket reopened: crowd dropped this connection's subscriptions
// with the old socket, so every stream subscribes again from its cursor.
function onAgentStreamsReopened() {
  for (const stream of agentStreams.values()) agentStreamSubscribe(stream, false);
}
