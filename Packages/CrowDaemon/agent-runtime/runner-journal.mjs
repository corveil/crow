// The runner's outbound event journal (crow#1618).
//
// Every event the runner sends crowd is written here first and stays until
// crowd acks it, so nothing is lost while crowd is away (restarting, upgrading
// or crashed): on reconnect the runner resends everything after crowd's
// `ack_through`. If the runner itself dies, crowd reads this file and stores
// what it never acked before it removes the runner's files.
//
// File format, one JSON object per line:
//   {"runner_seq":7,"event_id":"<runner_id>:7","event":{…}}   an event
//   {"ack":7}                                                  crowd stored 1…7
// A reader applies the lines in order. Superseded entries (an older snapshot of
// a streaming item) simply aren't rewritten when the file is compacted; a
// reader that still sees one stores a snapshot the newer one replaces anyway.

import fs from 'node:fs';

/** At this many bytes of unacked events the runner interrupts the turn. */
export const JOURNAL_CAP_BYTES = 64 * 1024 * 1024;

/**
 * Which streaming item an event belongs to, so only its newest snapshot is
 * kept while crowd is away. `tag` marks this entry; `drops` names the tag of
 * earlier unacked entries this one makes redundant.
 *
 * - The runtime event contract (ADR 0035): `item.upserted` is a full snapshot
 *   and replaces earlier snapshots and deltas of its item; `item.delta` appends
 *   to the snapshot before it and replaces nothing.
 * - The sidecar's chat vocabulary (until crow#1617 replaces it): a `delta` is
 *   streamed text that the `assistant` event after it carries whole.
 *
 * @returns {{tag: string|null, drops: string|null}}
 */
export function streamKey(event) {
  const none = { tag: null, drops: null };
  if (!event || typeof event !== 'object') return none;
  const item = event.payload && event.payload.item_id;
  if (event.type === 'item.upserted' && item) return { tag: 'item:' + item, drops: 'item:' + item };
  if (event.type === 'item.delta' && item) return { tag: 'item:' + item, drops: null };
  if (event.kind === 'delta') return { tag: 'chat:delta', drops: null };
  if (event.kind === 'assistant') return { tag: null, drops: 'chat:delta' };
  return none;
}

/**
 * @param {object} opts
 * @param {string|null} opts.path  The journal file; null keeps it in memory (tests).
 * @param {number} [opts.capBytes]
 */
export function createJournal({ path, capBytes = JOURNAL_CAP_BYTES, fsImpl = fs } = {}) {
  // Unacked entries in runner_seq order: {runner_seq, event_id, event, line, tag}.
  let entries = [];
  let liveBytes = 0;
  let fileBytes = 0;
  let acked = 0;
  let fd = null;

  function open() {
    if (!path) return;
    fd = fsImpl.openSync(path, 'a', 0o600);
    try { fileBytes = fsImpl.fstatSync(fd).size; } catch (_) { fileBytes = 0; }
  }

  function write(line) {
    if (!path) return;
    if (fd == null) open();
    fsImpl.writeSync(fd, line);
    fileBytes += Buffer.byteLength(line);
  }

  function drop(predicate) {
    const kept = [];
    for (const e of entries) {
      if (predicate(e)) liveBytes -= Buffer.byteLength(e.line);
      else kept.push(e);
    }
    entries = kept;
  }

  /** Rewrite the file with only the live entries (and the ack point). */
  function compact() {
    if (!path) return;
    const tmp = path + '.tmp';
    const body = (acked ? JSON.stringify({ ack: acked }) + '\n' : '') + entries.map((e) => e.line).join('');
    fsImpl.writeFileSync(tmp, body, { mode: 0o600 });
    fsImpl.renameSync(tmp, path);
    if (fd != null) { try { fsImpl.closeSync(fd); } catch (_) { /* ignore */ } }
    fd = null;
    open();
  }

  function maybeCompact() {
    // Acks and superseded snapshots only grow the file; rewrite it once the
    // dead part outweighs the live part.
    if (path && fileBytes > 2 * liveBytes + 1024 * 1024) compact();
  }

  return {
    /**
     * Journal one event before it is sent. Returns `{overCap}`: true once the
     * unacked events reach the cap.
     */
    append(entry) {
      const record = { runner_seq: entry.runner_seq, event_id: entry.event_id, event: entry.event };
      const line = JSON.stringify(record) + '\n';
      const { tag, drops } = streamKey(entry.event);
      if (drops) drop((e) => e.tag === drops);
      entries.push(Object.assign(record, { line, tag }));
      liveBytes += Buffer.byteLength(line);
      write(line);
      maybeCompact();
      return { overCap: liveBytes >= capBytes };
    },

    /** crowd stored everything up to `through`. */
    ack(through) {
      if (!Number.isInteger(through) || through <= acked) return;
      acked = through;
      drop((e) => e.runner_seq <= through);
      write(JSON.stringify({ ack: through }) + '\n');
      maybeCompact();
    },

    /** The unacked entries after `seq`, oldest first, as wire records. */
    after(seq) {
      return entries.filter((e) => e.runner_seq > seq)
        .map((e) => ({ runner_seq: e.runner_seq, event_id: e.event_id, event: e.event }));
    },

    get pending() { return entries.length; },
    get liveBytes() { return liveBytes; },
    get acked() { return acked; },
    compact,

    close() {
      if (fd != null) { try { fsImpl.closeSync(fd); } catch (_) { /* ignore */ } }
      fd = null;
    },

    /** Delete the file (everything was acked). */
    remove() {
      this.close();
      if (!path) return;
      for (const p of [path, path + '.tmp']) {
        try { fsImpl.unlinkSync(p); } catch (_) { /* not there */ }
      }
    },
  };
}

/**
 * Read a journal file back: what a dead runner never had acked. The same
 * rules crowd applies in Swift (`AgentRunnerJournal`), kept here so the node
 * tests pin the format.
 */
export function readJournal(text) {
  let acked = 0;
  const events = new Map();
  for (const line of String(text).split('\n')) {
    if (!line.trim()) continue;
    let obj;
    try { obj = JSON.parse(line); } catch (_) { continue; } // a torn last line
    if (Number.isInteger(obj.ack)) {
      acked = Math.max(acked, obj.ack);
    } else if (Number.isInteger(obj.runner_seq)) {
      events.set(obj.runner_seq, obj);
    }
  }
  return {
    acked,
    events: [...events.values()].filter((e) => e.runner_seq > acked).sort((a, b) => a.runner_seq - b.runner_seq),
  };
}
