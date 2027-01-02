# SDK runtime event store

A session that runs on the SDK runtime ([ADR 0035](adr/0035-sdk-runtime-for-claude-sessions.md)) has no tmux pane to read. Its runner emits typed events instead, and crowd keeps them in `agent-runtime.sqlite`, beside `store.json` in Crow's data directory (`~/Library/Application Support/crow/` on macOS). This page describes that store (crow#1619). The event contract it stores is in `Packages/CrowCore/Sources/CrowCore/AgentRuntime/`.

The store never reads or writes Claude's JSONL transcript. That stays the conversation record that log sync, handoff and resume read.

## Where the code is

| Piece | File |
|---|---|
| The store (an actor) | `Packages/CrowPersistence/Sources/CrowPersistence/AgentEvents/AgentEventStore.swift` |
| Schema and migrations | `…/AgentEvents/AgentEventStoreSchema.swift` |
| Commit batching | `…/AgentEvents/AgentEventBatcher.swift` |
| The projection reducer (pure) | `Packages/CrowCore/Sources/CrowCore/AgentRuntime/AgentProjection.swift` |
| crowd opens, prunes and closes it | `Packages/CrowDaemon/Sources/CrowDaemon/AgentEventStoreHost.swift` |

crowd opens the file at startup when the SDK runtime is on (`crow agents set --sdk-runtime true`) or when an earlier run left the file behind. Otherwise it opens it before the first SDK runner starts, so turning the runtime on while crowd runs needs no restart, and a Crow that never turned the runtime on has no file (crow#1677). Until the file opens, the store reads as empty. A file that can't be opened refuses every SDK runner start with the reason: a runtime switch leaves the session on its terminal, and an SDK Manager whose runner won't start moves to a terminal after a few tries. It closes the file before it exits or re-execs. The file, and its `-wal` and `-shm` files, are owner-only (0600), like `store.json`: they hold full tool inputs.

On Linux, building `crowd` needs the SQLite headers (`apt install libsqlite3-dev`). macOS ships them in its SDK.

## Tables

The schema version is `PRAGMA user_version`. Migrations only move forward, and a file from a newer Crow is refused rather than misread. The file uses WAL, `synchronous=NORMAL` and `auto_vacuum=INCREMENTAL`.

| Table | One row per | Holds |
|---|---|---|
| `agent_events` | stored event | A global `seq`, a dense per-session `session_seq`, the unique `event_id`, the runner and command it came from, `type`, `occurred_at`, and the `payload_json`. This is a replay window, not the source of truth. |
| `agent_command_receipts` | command id | `accepted` or `rejected`, the result `session_seq`, and the error. |
| `agent_items` | item | The latest snapshot, its thread (`main` or the launching task call), kind, status and ordinal. Schema version 3 adds an index on `(session_id, thread_id, ordinal)`, which one thread's page reads by (crow#1732). |
| `agent_turns` | turn | Status, start and end, usage, cost and failure class. |
| `agent_runtime_requests` | request | The latest snapshot, its kind, status and response capability. |
| `agent_tasks` | task | The latest `task.updated` snapshot (crow#1695), its kind, status, launching item, start and end. Schema version 2 adds it. |
| `agent_session_status` | session | The status row (`AgentSessionStatus`) and the reducer's counters. The row keeps the latest suggested next message (`suggestion.updated`, crow#1734) until a `turn.started` or `session.started` clears it, so a snapshot carries it to a reloaded view. |
| `agent_streams` | session | The high-water `session_seq` and the pruned-through `session_seq`. |
| `agent_runner_cursors` | runner | The newest event stored from that runner. It survives pruning. |

Every projection row holds its snapshot in `payload_json` and copies the fields readers filter on into columns.

### Query indexes

Three partial indexes keep a snapshot's time to its page instead of the session's age: the main conversation's task lists (`agent_items_task_list`), ended tasks by the call that launched them (`agent_tasks_ended_item`), and the tokens of turns that have ended (`agent_turns_tokens`). SQLite uses a partial index only when the query states its condition, so both take it from `AgentEventStoreSchema`.

They are not migrations and don't raise the schema version, because an older Crow refuses a file with a newer one. An index needs no such guard: SQLite keeps it right whichever build writes. So going back a version keeps every session's history. Add an index that only makes a read faster to `queryIndexes`; anything that changes what a row means is a migration.

A new file gets them when it is created. In an older file, the maintenance task builds them after startup (`buildQueryIndexes`). It first reads each table 200 rows at a time and lets other sessions' reads and writes in between, so the one `CREATE INDEX` that holds the store finds its pages in the file cache. Until it is done, snapshots give the same answers, only slower. If crowd dies part-way, the next launch builds what is missing.

## Writing

`append(session:events:command:)` does everything in one transaction:

1. With a command, it reserves the command's receipt first. If the command id was already accepted, nothing is written and the earlier result comes back. If it was rejected, the earlier error is thrown again. A command id another session already used is refused.
2. It skips events whose `event_id` is already stored. It also skips any event at or below the newest `runner_seq` stored from that runner. A runner's resend after a reconnect is harmless, even for events already pruned or dropped as superseded.
3. It gives each new event the session's next `session_seq`.
4. It folds every event into the projections with `AgentProjection.apply`. It loads only the rows the reducer reads: the status row, the rows the batch names, the active and latest turns, the pending requests, every live task and the call that launched it, and the active turn's open items. The reducer reads nothing else, so the projections come out the same however the events were batched.
5. It moves the session's high-water mark.

If anything fails, for example an event of another session or one with a newer contract version, the whole batch rolls back. After a commit, the stored events are published on `committedBatches()`. A rolled-back batch publishes nothing. Each stream holds at most 256 unread batches (`bufferingNewest:`). A consumer that falls further behind loses the oldest, sees the gap in `session_seq`, and reads what it missed with `events(session:after:)`.

A runner's events must arrive in `runner_seq` order. Gaps are fine, because a runner replaying its journal skips snapshots a later one replaced. But a batch that failed must be appended again before anything later from its runner. The per-runner cursor is a high-water mark, the same one a reconnecting runner resumes after, so an event stored ahead of an earlier one would make that one look already stored when it is resent.

`AgentEventBatcher` collects one session's events and commits a batch at 64 events, 1 MiB, or 100 ms after the batch's first event. Before it commits, it drops an item snapshot that a later snapshot of the same item replaces. It does so only when no other item, turn or request first appears between the two, so first-appearance order (and with it the ordinals) is kept. Its report lists every id the runner can stop resending: stored, already stored, or superseded. A commit that fails acks nothing and keeps its events. They go first in the next commit, at the next flush or a second later, so the batcher keeps to the ordering rule above.

## Reading

Each read runs in one read transaction:

- `events(session:after:limit:maxBytes:)` returns a page and both marks. It sets `snapshotRequired` when the cursor is older than the pruned-through mark.
- `snapshot(session:thread:itemLimit:beforeOrdinal:maxBytes:)` returns the status row, the pending requests and one thread's newest items, with `hasMoreBefore` and the `snapshotSessionSeq` they reflect. `thread` is `main` by default, or a subagent's thread, named by its task call's item id (crow#1732); each pages on its own, so a subagent's items never push the main conversation's first prompts out of its page. `nil` pages every thread together, for tests and tools that read them all. The main conversation's newest page (no `beforeOrdinal`) also returns `taskList`, the main conversation's most recently updated `todo_list` item, wherever it sits. A list keeps the ordinal of the call that started it, so in a long run it can be older than every item in the page. Any thread's newest page also returns `requestItems` (crow#1732): each pending request's tool call and the calls above it, up to the main conversation, oldest first, whether or not the page holds them, with their turns in `turns`. A subagent's request asks about a call in its own thread, so the main conversation's reader needs them to show the command and the subagent that asks. Every page returns `tasks` too (crow#1698): every live task, and each ended one that an item in the page launched or a turn in the page woke on, so a reader of the page needs none of their `task.updated` events.
- `tasks(session:includeEnded:)` returns the session's tasks oldest first: the running ones, or every one kept. A task outlives its turn, and a runner's `session.ended` ends the live ones as `interrupted`, with the calls that launched them.
- `statusRows()` and `coldLoad()` rebuild crowd's view after a restart from the projections alone, with no transcript and no runner.
- `pendingRequests(session:)`, `receipt(commandID:)` and `lastEventID(runnerID:)` read one thing each.
- `recoveryView(session:turnLimit:)` is restart recovery's read (#1625), in one transaction: the status row, the newest turns first, the latest turn's requests whatever their status, the pending requests, and the active turn's open items. Recovery settles a dead runner's turn with explicit events of its own, ids `crowd:recovery:<session>:…`, so a batch written twice is stored once.

## Retention

A pruner runs at startup and every 10 minutes, after building any query index the file lacks.

- For each session, it keeps the last 24 hours of events and at least the newest 2,000. It commits the new pruned-through mark before it deletes any row. A crash between the two leaves extra rows, never a gap a reader could replay across.
- Receipts are kept for 7 days, whether or not their events were pruned.
- Projections are kept while the session exists. A session that is gone from `store.json` has all its rows deleted. An empty session list deletes nothing, and neither does the list of a `store.json` that could not be read and began again empty. That store has a `sessionsLostAt` date, and while it does, no session's rows are deleted by this cleanup, also not those of sessions you delete later. There are two ways to end it, both with crowd stopped:
  - Put `store.json.bak` back as `store.json`. It is an exact copy of the file Crow could not read, so it first has to be repaired, or opened with a Crow version that can read it. `crowd.log` has the decoding error. There is no copy when `store.json` was there but could not be opened at all.
  - Give the old sessions up: remove the `sessionsLostAt` line from `store.json`. The next cleanup then deletes the rows of every session that isn't in it.
- Then `PRAGMA incremental_vacuum` returns the free pages.

Deleting a long session takes seconds, so the pruner works in short steps, each its own transaction, and leaves the store to other sessions for at least 10 ms between two. A session's status row, runner cursors and stream marks go last, in the transaction that finds nothing else of it left. An event that arrives mid-delete is stored as usual and deleted with the rest. A delete that is cut short, by a crash or by `crowd` stopping, leaves those marks, and the next prune finds the session by them and finishes it.

## Checking a live store

```bash
sqlite3 -readonly "$HOME/Library/Application Support/crow/agent-runtime.sqlite" \
  'PRAGMA user_version; PRAGMA journal_mode; SELECT name FROM sqlite_master WHERE type="table" ORDER BY name;'
sqlite3 -readonly "$HOME/Library/Application Support/crow/agent-runtime.sqlite" \
  "SELECT session_id, high_water, pruned_through FROM agent_streams"
```
