// A Codex thread's earlier turns, read back from Codex (crow#1874), as
// runtime-history.mjs reads Claude's back from its transcript (crow#1686).
//
// A Codex session switched from the terminal to the SDK runtime keeps its
// thread: the runner resumes it by id, so Codex remembers every turn. But
// the SDK view draws only the event stream, and crowd's store holds only
// what runners emitted. So when crowd starts a Codex runner with
// `import_history` (its store holds no items for the session yet), the
// runner reads the thread's turns back and emits them, through the same
// translator as live notifications (codex-events.mjs, `imported`), before
// anything live. The view then draws them as it draws any finished turn.
//
// From `thread/turns/list`, newest first with every item (`itemsView: full`),
// not from the rollout file: Codex rebuilds its turns and typed items from
// the rollout itself, the same items its live `item/completed` notifications
// carry, so an imported row has the id and shape the live one would have had,
// and a change to the rollout's format is Codex's to absorb. Probed on 0.171.0
// (crow#1874): a thread `codex exec` wrote came back with every turn, its user
// message, reasoning, command (output and exit code) and reply, their times,
// and the turn's status and duration. The read takes no writer lock: it
// worked while another app-server held the thread, and on an archived one.
// Not `thread/read` with `includeTurns`, which reads the whole thread at once
// and which 0.171.0 deprecates for paginated threads (a `deprecationNotice`
// names `thread/turns/list`). Paging newest first also stops once the cap is
// passed, so a long thread costs only the pages that can be shown.

// What it can't show: a command Codex's auto-review declined is missing from
// Codex's history (ADR 0042's probe); a subagent's own items are in its own
// thread, which isn't read (its task row shows, with what its parent's calls
// say of it); and each turn's token usage, which Codex's history doesn't
// keep. Codex marks a turn it holds only a summary of (`itemsView` other than
// `full`); a notice says so.
//
// Bounded like Claude's import: the newest turns that fit in
// HISTORY_MAX_EVENTS events and HISTORY_MAX_BYTES bytes. Older turns stay in
// Codex only, and a `history_partial` notice says so.
//
// Only Node built-ins, runtime-events.mjs, runtime-history.mjs's caps and
// codex-events.mjs.

import { createHash } from 'node:crypto';
import { codexIds, createCodexTranslator } from './codex-events.mjs';
import { HISTORY_MAX_BYTES, HISTORY_MAX_EVENTS, HISTORY_PARTIAL_CODE } from './runtime-history.mjs';
import { MAX_TOOL_OUTPUT_TEXT_BYTES, utf8Prefix, wireBytes } from './runtime-events.mjs';

/** The notice that says older turns were left out: Codex keeps them. */
export const CODEX_HISTORY_PARTIAL_TEXT = 'Earlier turns are in Codex\'s history only.';
/** The notice's code when Codex holds some turns as a summary only (`itemsView`). */
export const CODEX_HISTORY_SUMMARY_CODE = 'history_summary';
/** How long the whole read may take: inside crowd's 30 s wait for the start, after the load (25 s at most). */
export const HISTORY_READ_TIMEOUT_MS = 4_000;
/** Turns asked for per `thread/turns/list` page. */
export const HISTORY_PAGE_TURNS = 25;
/** Pages read at most: 1,000 turns, past any that fit in HISTORY_MAX_EVENTS (3 events each at least). */
export const HISTORY_MAX_PAGES = 40;

const IMAGE_MEDIA_TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);
const realClock = {
  now: () => Date.now(),
  setTimeout: (fn, ms) => setTimeout(fn, ms),
  clearTimeout: (timer) => clearTimeout(timer),
};
const FINAL_TURN = new Set(['completed', 'interrupted', 'failed']);

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }
function ms(v) { return typeof v === 'number' && Number.isFinite(v) && v > 0 ? v : null; }
function secondsMs(v) { return typeof v === 'number' && Number.isFinite(v) && v > 0 ? v * 1000 : null; }

/** A turn's items, the ones with an id and a type. */
function itemsOf(turn) {
  return (Array.isArray(turn.items) ? turn.items : []).filter((i) => isRecord(i) && str(i.id) && str(i.type));
}

/** What a data-URL image is, as a user item lists it: never the bytes. */
function imageRef(url) {
  const m = /^data:([^;,]+);base64,(.*)$/s.exec(str(url));
  if (!m || !IMAGE_MEDIA_TYPES.has(m[1])) return null;
  const bytes = Buffer.from(m[2], 'base64');
  return { media_type: m[1], byte_length: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') };
}

/** A user message's text, capped like a tool's output, and its images. */
export function userContent(item) {
  const content = Array.isArray(item.content) ? item.content.filter(isRecord) : [];
  const text = content.filter((c) => c.type === 'text').map((c) => str(c.text)).join('\n');
  const images = content.filter((c) => c.type === 'image').map((c) => imageRef(c.url)).filter(Boolean);
  return { text: utf8Prefix(text, MAX_TOOL_OUTPUT_TEXT_BYTES), images };
}

/** How a stored turn ended. One still `inProgress` stopped with the Codex that ran it. */
function turnStatus(turn) {
  return FINAL_TURN.has(turn.status) ? turn.status : 'interrupted';
}

/**
 * The turns as the import walks them, oldest first: each with its opener
 * (the user message that began it, or null when Codex began it itself), its
 * other items, and an estimate of its events (one per item, three for the
 * turn and its user item).
 */
export function readTurns(turns) {
  return (Array.isArray(turns) ? turns : []).filter((t) => isRecord(t) && str(t.id)).map((t) => {
    const items = itemsOf(t);
    const opener = items[0] && items[0].type === 'userMessage' ? items[0] : null;
    const rest = opener ? items.slice(1) : items;
    return { turn: t, opener, items: rest, cost: 3 + rest.length };
  });
}

/** Where to cut the newest turn so its opener and its newest items fit in `budget` events. */
function partialFrom(turn, budget) {
  return Math.max(0, Math.min(turn.items.length, turn.items.length - Math.max(0, budget - 3)));
}

/**
 * Translate `turns[first…]` (the first from its item `from`) with one
 * imported translator. Returns each turn's events, and the events that end
 * what the turns left running.
 */
function translateWindow({ sessionId, threadId, turns, first, from, limits }) {
  let now = 0;
  // Each item's own time; never back.
  const setTime = (t) => { if (t !== null && t > now) now = t; };
  const clock = { now: () => now, setTimeout: () => 0, clearTimeout: () => {} };
  let bucket = [];
  // The thread is named so the ids are its own; the live session announces it.
  const emit = (e) => { if (e.type !== 'session.started') bucket.push(e); };
  const translator = createCodexTranslator({ sessionId, emit, clock, limits, imported: true });
  const head = turns[first];
  setTime(head ? secondsMs(head.turn.startedAt) || (head.opener && ms(head.opener.startedAtMs)) : null);
  translator.sessionStarted({ threadId }, { announce: false });
  const out = [];
  for (let t = first; t < turns.length; t++) {
    const { turn, opener, items } = turns[t];
    bucket = [];
    setTime(secondsMs(turn.startedAt));
    let message = null;
    if (opener) {
      setTime(ms(opener.startedAtMs));
      message = translator.userMessage({
        commandId: str(opener.clientId) || opener.id, ...userContent(opener), delivery: 'start', wait: false,
      });
    }
    translator.importedTurnStarted({ nativeTurnId: turn.id, status: turnStatus(turn), message });
    for (const item of t === first ? items.slice(from) : items) {
      setTime(ms(item.startedAtMs));
      setTime(ms(item.completedAtMs));
      let sent = item;
      if (item.type === 'userMessage') {
        // A message the operator sent while the turn ran, which Codex took in then.
        const steer = translator.userMessage({
          commandId: str(item.clientId) || item.id, ...userContent(item), delivery: 'steer', wait: false,
        });
        sent = { ...item, clientId: steer.commandId };
      }
      translator.notification('item/completed', { threadId, turnId: turn.id, item: sent, completedAtMs: ms(item.completedAtMs) || now });
    }
    setTime(secondsMs(turn.completedAt));
    translator.importedTurnEnded({ status: turnStatus(turn), durationMs: turn.durationMs, error: turn.error });
    out.push({ turn: t, turnId: codexIds.turn(turn.id), events: bucket });
  }
  // A subagent a later read can't settle died with the Codex that ran it.
  bucket = [];
  translator.appServerGone({ forced: true });
  return { turns: out, end: bucket };
}

/**
 * The events to import for `turns` (oldest first): the newest that fit in
 * `maxEvents` and `maxBytes`, with a `history_partial` notice first when
 * older turns (`older`: ones that weren't read), or the start of the oldest
 * one kept, were left out, and a `history_summary` notice when Codex holds a
 * kept turn as a summary only. No `session.started`: the live session
 * announces the thread. `runner_seq` counts from 1 in order; the runner
 * numbers them again as it sends them.
 *
 * Returns `{events, turnsShown, turnsTotal, partial}`; `turnsTotal` is null
 * when older turns weren't read, so their number isn't known.
 */
export function translateCodexHistory({
  sessionId, threadId, turns: raw, older = false, limits, maxEvents = HISTORY_MAX_EVENTS, maxBytes = HISTORY_MAX_BYTES,
}) {
  const turns = readTurns(raw);
  if (!turns.length) return { events: [], turnsShown: 0, turnsTotal: older ? null : 0, partial: older };
  // Room for the two notices.
  const eventBudget = Math.max(1, maxEvents - 2);
  const byteBudget = Math.max(1, maxBytes - 2048);

  // The window, from estimates: whole turns, newest first, while they fit;
  // the newest alone may be cut to its newest items.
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
    const out = translateWindow({ sessionId, threadId, turns, first, from, limits });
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
    // One turn left, still over: keep the newer half of its items.
    const lone = turns[kept[0].turn];
    const start = kept[0].turn === first ? from : 0;
    const next = start + Math.max(1, Math.ceil((lone.items.length - start) / 2));
    if (next > lone.items.length || next <= start) break;
    first = kept[0].turn;
    from = next;
  }

  const keptTurns = new Set(kept.map((b) => b.turnId));
  // Events about a turn left out (a subagent's task row a later turn
  // reported on) would land under a turn the store doesn't have. A plan is
  // the exception: the Tasks panel shows the latest wherever it started.
  const inWindow = (e) => e.type !== 'item.upserted' || e.payload.kind === 'todo_list' || keptTurns.has(e.payload.turn_id);
  const events = [];
  const shownFirst = kept.length ? kept[0].turn : turns.length;
  const partial = older || shownFirst > 0 || (shownFirst === first && from > 0);
  const turnsTotal = older ? null : turns.length;
  const firstAt = kept.length ? (kept[0].events.find((e) => e.at) || {}).at : null;
  const notice = (code, text, data) => events.push({
    v: 1, session_id: sessionId, runner_seq: 0, at: firstAt || new Date(0).toISOString(), type: 'notice',
    payload: { level: 'info', code, text, data },
  });
  if (partial) {
    // How many turns there are only when every one was read.
    notice(HISTORY_PARTIAL_CODE, CODEX_HISTORY_PARTIAL_TEXT,
      turnsTotal === null ? { turns_shown: kept.length } : { turns_shown: kept.length, turns_total: turnsTotal });
  }
  const summaries = kept.filter((b) => {
    const view = turns[b.turn].turn.itemsView;
    return view !== undefined && view !== null && view !== 'full';
  }).length;
  if (summaries) {
    notice(CODEX_HISTORY_SUMMARY_CODE,
      `Codex keeps ${summaries === 1 ? 'one earlier turn' : `${summaries} earlier turns`} as a summary only, so ${summaries === 1 ? 'it shows' : 'they show'} without all of ${summaries === 1 ? 'its' : 'their'} steps.`,
      { turns: summaries });
  }
  for (const b of kept) for (const e of b.events) if (inWindow(e)) events.push(e);
  for (const e of end) if (inWindow(e)) events.push(e);
  events.forEach((e, i) => { e.runner_seq = i + 1; });
  return { events, turnsShown: kept.length, turnsTotal, partial };
}

/**
 * What `request()` resolves to, or a rejection with `late()` once `ms` have
 * passed on `clock`, whichever comes first.
 */
function withinBudget(clock, ms, request, late) {
  return new Promise((resolve, reject) => {
    const timer = clock.setTimeout(() => reject(late()), ms);
    let answer;
    try {
      answer = request();
    } catch (e) {
      answer = Promise.reject(e);
    }
    Promise.resolve(answer).then(
      (value) => { clock.clearTimeout(timer); resolve(value); },
      (error) => { clock.clearTimeout(timer); reject(error); },
    );
  });
}

/**
 * Read `threadId`'s turns from Codex, newest first, a page of `pageTurns` at
 * a time (`thread/turns/list`, every item), until there are none left or the
 * pages hold more than `maxEvents` or `maxBytes` could show. Within
 * `timeoutMs` in all, on `clock`: a first page that fails or doesn't come in
 * time fails the read, and a later one ends it with the newer turns it has.
 *
 * The time limit is the read's own, never the request's: codex-app-server.mjs
 * retires (kills) a process whose request outlives its deadline, since an
 * unanswered request's outcome is unknown. A read changes nothing, so the
 * pages go without a deadline and an answer that comes too late is dropped;
 * Codex lives on to run the session (crow#1874 review). So does a page over
 * the client's 128 MiB cap (inline images, say): sent with `dropOversized`,
 * it fails the page, not the process.
 *
 * Returns `{turns, older}`: the turns oldest first, and whether older ones
 * weren't read.
 */
export async function readCodexTurns({
  client, threadId, timeoutMs = HISTORY_READ_TIMEOUT_MS, clock = realClock,
  maxEvents = HISTORY_MAX_EVENTS, maxBytes = HISTORY_MAX_BYTES, pageTurns = HISTORY_PAGE_TURNS, maxPages = HISTORY_MAX_PAGES,
}) {
  const started = clock.now();
  const newestFirst = [];
  let cursor = null;
  let events = 0;
  let bytes = 0;
  const tooLate = () => new Error(`Codex didn't list the thread's turns in ${Math.round(timeoutMs / 1000)} s`);
  for (let page = 0; page < maxPages; page++) {
    const left = timeoutMs - (clock.now() - started);
    if (left <= 0) {
      if (!newestFirst.length) throw tooLate();
      return { turns: newestFirst.reverse(), older: true };
    }
    let answer;
    try {
      answer = await withinBudget(clock, left, () => client.request('thread/turns/list', {
        threadId, cursor, limit: pageTurns, sortDirection: 'desc', itemsView: 'full',
      }, { timeoutMs: null, dropOversized: true }), tooLate);
      if (!isRecord(answer) || !Array.isArray(answer.data)) throw new Error('Codex answered thread/turns/list without its turns');
    } catch (e) {
      if (!newestFirst.length) throw e;
      return { turns: newestFirst.reverse(), older: true };
    }
    for (const turn of answer.data) {
      if (!isRecord(turn)) continue;
      newestFirst.push(turn);
      events += 3 + (Array.isArray(turn.items) ? turn.items.length : 0);
      bytes += wireBytes(turn);
    }
    cursor = str(answer.nextCursor) || null;
    if (!cursor || !answer.data.length) return { turns: newestFirst.reverse(), older: false };
    // Enough to fill the window: older turns could only be left out.
    if (events > maxEvents || bytes > maxBytes) return { turns: newestFirst.reverse(), older: true };
  }
  return { turns: newestFirst.reverse(), older: true };
}

/**
 * Read `threadId`'s turns from Codex (readCodexTurns, on the session's own
 * app-server `client`) and translate the newest. Throws when Codex can't
 * list them; the runner reports that and goes on: the thread itself is
 * loaded.
 *
 * Returns `{events, turnsShown, turnsTotal, partial}`.
 */
export async function importCodexHistory({
  client, sessionId, threadId, limits, clock, timeoutMs = HISTORY_READ_TIMEOUT_MS,
  maxEvents = HISTORY_MAX_EVENTS, maxBytes = HISTORY_MAX_BYTES, pageTurns = HISTORY_PAGE_TURNS,
}) {
  const { turns, older } = await readCodexTurns({ client, threadId, timeoutMs, clock, maxEvents, maxBytes, pageTurns });
  return translateCodexHistory({ sessionId, threadId, turns, older, limits, maxEvents, maxBytes });
}
