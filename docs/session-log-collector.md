# Session-log collector (CROW-1056)

Crow collects durable coding-session logs and — **opt-in per workspace, OFF by
default** — uploads them to Corveil as session-transcript artifacts, with the
Crow session's metadata attached. This is the **producer** side of epic
[corveil/corveil#2425](https://github.com/corveil/corveil/issues/2425); the
storage/endpoint side is [#2426](https://github.com/corveil/corveil/issues/2426)
(merged in corveil/corveil#2433).

## Why the adapter owns log locations

Crow persists **no** transcript of its own — terminal scrollback is
tmux-memory-only, captured on demand for browser replay, never written to disk.
But **each harness writes its own durable logs**, in a different place and
format. The `CodingAgent` adapter already knows how to launch each harness, so it
also declares where that harness's logs live, via a new protocol capability:

```swift
func logSources(worktreePath: String, harnessSessionID: String?) -> [AgentLogSource]
```

The protocol-extension default returns `[]` (the same opt-in idiom as
`fallbackCandidates`), so a harness whose on-disk location is unconfirmed
contributes nothing rather than uploading the wrong bytes.

## Harness coverage

**Claude Code**, **Codex**, **Grok Build**, **Cursor**, **OpenCode**,
**Antigravity**, and **Muse Code** are wired (CROW-1089, CROW-1098, CROW-1095,
CROW-1096, CROW-1107, CROW-1106). Claude and Grok partition their logs by working
directory, so a Crow worktree maps straight to that session's transcripts — Claude by
slugifying the path, Grok by URL-encoding it into the directory name. Codex, Cursor,
and Muse pool their stores globally, so they're attributed by **content** instead: the
source scans the whole tree but carries a `cwdFilter`, and the collector keeps only the
sessions whose recorded `cwd` matches the worktree. Codex records the cwd in its
rollout head (`AgentLogCwdReader`, `session_meta.payload.cwd`); Muse in its line-1
`runtime.session.metadata` record (`payload.record.workspace_root`); Cursor in the
sibling `meta.json` (`CursorStore.recordedCwd`). A session with no readable cwd is
dropped, never guessed. OpenCode (1.17.10+, Crow's documented window) keeps its
sessions in a **SQLite database**, not a file per session, so each `.openCodeStore`
source is a whole database, and attribution is by the session row's `directory` column
read **inside** it (`OpenCodeStore`) rather than by dropping files; see
[OpenCode's databases](#opencodes-databases). Antigravity's transcript records **no cwd at
all**, so none of these approaches works; it's attributed by a **runtime
conversation→worktree map** Crow builds from its own hooks (see the row below).

> **Platform.** The SQLite reader needs the `SQLite3` module. The Crow daemon that
> runs the collector is macOS-only (an SDK module there); on the Linux CI lane, which
> compiles `crowd`/`crow` but runs no daemon, `OpenCodeStore` is a compiled no-op and
> its behavioral tests are gated to `canImport(SQLite3)` (they run on macOS).

| Harness | On-disk location | Status |
|---|---|---|
| `claude-code` | `~/.claude/projects/<slug>/<uuid>.jsonl` (slug = worktree path, every non-alphanumeric → `-`) | **Wired.** One artifact per session; multiple `.jsonl` under the slug dir are concatenated. |
| `codex` | `~/.codex/sessions/<YYYY>/<MM>/<DD>/rollout-<ts>-<uuid>.jsonl` (already NDJSON; cwd in the first-line `session_meta.payload.cwd`) | **Wired.** Recursive `.logDir` source with a `cwdFilter`; the collector keeps only cwd-matching rollouts and concatenates them (`~/.codex/archived_sessions` and `.../log` are not scanned). |
| `cursor` | `~/.cursor/chats/<chatId>/<subId>/store.db` (CLI store; cwd in the sibling `meta.json`) | **Wired.** Recursive `.sqlite` source (`fileExtension: db`) with a `cwdFilter`; `CursorStore` follows the `meta['0'].latestRootBlobId` root blob's ordered message-blob refs and emits each message's JSON as one NDJSON line. Not the Cursor IDE's `state.vscdb`. |
| `grok` | `<$GROK_HOME or ~/.grok>/sessions/<url-encoded-cwd>/<uuid>/chat_history.jsonl` (already NDJSON; directory name is the cwd URL-encoded, `/`→`%2F`) | **Wired.** Recursive `.jsonl` source pointed at the encoded worktree directory, filtered to `chat_history.jsonl`; attribution is exact by construction (no `cwdFilter`), so sibling `events.jsonl` / `prompt_history.jsonl` are left out. ⚠️ **1.x only.** Grok Build 2.0.31, run through `grok agent stdio`, saved its session in `<grok home>/agent-host/sessions/<id>/session.sqlite`, which this source doesn't read, so nothing is collected ([#2040](https://github.com/corveil/crow/issues/2040)). A Grok Build session on the [SDK runtime](agent-runtime.md#grok-build) runs `grok agent stdio` on either version, so its transcript is collected on 1.x and not on 2.x ([#2042](https://github.com/corveil/crow/issues/2042)). |
| `opencode` | `~/.local/share/opencode/opencode.db` (the user's; `$XDG_DATA_HOME`-aware) and `~/.local/share/crow/opencode/crow.db` (Crow's own, for sessions on the SDK runtime), via `OpenCodeHome`. SQLite; cwd in the session row's `directory` | **Wired.** One `.openCodeStore` source per database; `OpenCodeStore` selects the cwd-matched top-level sessions and reassembles each into ordered NDJSON, stamped `.logDir` on upload. OpenCode 1's tables and OpenCode 2's are both read ([details](#opencodes-databases)). Child sessions excluded; the pre-1.17 JSON `storage/` tree is not read. |
| `antigravity` | `~/.gemini/antigravity-cli/brain/<conv-id>/.system_generated/logs/transcript_full.jsonl` (JSONL; pooled globally, keyed by id) | **Wired (CROW-1107).** The transcript records **no cwd** (step records are `step_index`/`type`/`source`/`status`/`created_at`), so no `cwdFilter` can attribute it. Instead a **runtime conversation→worktree map** (`AntigravityConversationMap`) is built as Crow's Antigravity hooks fire: the `hook-event` handler records `conversationId → worktree`, where the worktree is taken from Crow's **own session ownership** (never the payload), and `logSources` returns exactly that worktree's `transcript_full.jsonl` files. A transcript with no map entry is dropped, never guessed. Checked on `agy` 1.6.5 ([#2043](https://github.com/corveil/crow/issues/2043)): the hook payload's `conversationId` and the path are as here, and this source found the transcripts of its `agy acp` sessions. A subagent has a conversation and a file of its own, also found through its hooks. A session on the [SDK runtime](agent-runtime.md#antigravity) has no hooks of Crow's: `crowd` records the conversation id its runner reports ([#2044](https://github.com/corveil/crow/issues/2044)), so the main transcript is collected and a subagent's isn't. |
| `muse` | `<${XDG_DATA_HOME:-~/.local/share}/muse>/sessions/<YYYY>/<MM>/<DD>/<id>/session.jsonl` (already NDJSON; cwd in the line-1 `runtime.session.metadata` record's `payload.record.workspace_root`) | **Wired** (content-filtered, Codex-style). Recursive `.logDir` source with a `cwdFilter`, `session`-prefixed and excluding the nested `subagent/` child sessions. ⚠️ The `workspace_root` key + store path are from Meta's dev cookbook and a third-party parse (`superbasedapp/observer`), **not verified against a live install** (Meta-auth-gated, CROW-1099) — the operator opted to wire against that evidence. Fails safe: a wrong key/path collects nothing, never misattributes. |

The framework (collector, normalizer, uploader, ledger, config, CLI) is
harness-general; wiring a deferred harness is implementing its `logSources`
override — plus, for a SQLite/blob store, a normalizer for that on-disk shape (the
Cursor `.sqlite` store is normalized by `CursorStore`; an OpenCode database by
`OpenCodeStore`). A globally-stored harness attributes by content rather than a
per-worktree path: Codex, Cursor, and Muse carry a `cwdFilter` (reading the cwd from
the rollout/journal head or a sibling `meta.json` as their shape dictates), while
OpenCode selects its rows by the session's `directory` column inside the database. A
directory-partitioned one maps the worktree path straight to its directory (Claude
and Grok).

Harnesses map to the artifact contract's `harness` value via
`LogSyncHarness(agentKind:)`. The four the server enumerates
(`claude`/`cursor`/`codex`/`opencode`) map directly. Grok, Antigravity, and Muse each
map to an internal case (`.grok` / `.antigravity` / `.muse`) that drives the local
ledger slot and the backfill display, but whose `wireValue` collapses to `unknown` on
the wire because the server's CHECK does not (yet) accept them — the upload is still
accepted and attributed (the true kind rides along in the `agent_kind` sidecar hint),
just not harness-typed. Every other kind maps to `unknown`.

### OpenCode's databases

There are two files, and a worktree can have sessions in both:

- **The user's**, `~/.local/share/opencode/opencode.db`: every `opencode` run in a
  terminal, Crow's terminal sessions included.
- **Crow's own**, `~/.local/share/crow/opencode/crow.db`: OpenCode sessions on the
  [SDK runtime](agent-runtime.md#opencode). `$CROW_OPENCODE_DATA` moves it, for the
  runner and for this.

There are two table layouts. `OpenCodeStore` goes by the tables it finds, not by a
version (crow#2038; checked on databases OpenCode 2.6.7 created and upgraded):

| | OpenCode 1 (1.17+) | OpenCode 2 |
|---|---|---|
| Sessions | `session` | `session_v2` |
| Messages | `message`, by `time_created` then `id` | `session_message`, by `seq` |
| Content | `part`, by `id` | `session_part`, by `ordinal`; inline in the message in databases from before that table |
| Lines uploaded | one per message, then one per part | one per message, its parts in `content` |

- **Each session starts with a header line** (`"type":"session"`) made from its row,
  in both layouts. Sessions from both files go into one transcript, oldest first.
- **An upgraded database has both layouts.** OpenCode 2 copies the old sessions into
  its own tables in the background and leaves the old tables in place. A session in
  both is read from OpenCode 2's, unless OpenCode 1 wrote to it later. One only in the
  old tables is read from there while the copying runs, or if OpenCode 1 started it
  after the copying ended. Otherwise it was deleted in OpenCode 2, and it isn't
  uploaded.
- **Not uploaded:** a session with no recorded directory, and child (subagent)
  sessions, which belong to a parent, like Claude's `subagents/`. The pre-1.17 JSON
  store under `<dataDir>/storage/` isn't read; OpenCode migrates it into the database.
- **A database that can't be read is logged**, once per `crowd` run, as
  `[LogSync] log-sync: OpenCode database <path> …`: it has neither layout (with the
  tables it does have), it is damaged, it is locked, or it can't be opened or read for
  now (no permission, too many open files, an I/O error). A **locked** one, or one that
  can't be opened **for now**, holds the upload until a later sweep, because the server
  keeps the first transcript for good. If the cause stays, so does the hold: fix it, or
  move the file away. A damaged or unknown one is left out whole, and what the other
  database has is uploaded. Later, `crow backfill upload` can send what was left out.
- **Crow changes no session data.** It opens the files read-only. One exception: a
  database in WAL mode (OpenCode's own mode) whose `-wal` file is gone can't be read
  that way on macOS, so SQLite is allowed to make the empty `-wal` and `-shm` files
  again, as the next `opencode` would.

## Pipeline

```
CrowDaemon.startLogSyncPoll (5-min tick, config read fresh each tick)
  └─ LogSyncCollector.sweep(appState):
       for each live session on an OPTED-IN workspace (SessionService.workspaceName):
         for EVERY known harness: agent.logSources(worktree) → resolve files
         (skip until quiescent: terminal status, or newest file older than quietPeriod)
         → normalize to NDJSON → redact gateway keys → gzip (cap on the compressed body)
         → TranscriptUploader → POST /api/crow-sessions/{sessionUID}/artifacts
         → record in the local ledger (idempotent)

SessionService.deleteSession (CLI, web UI, cleanup reaper)
  └─ LogSyncCollector.uploadBeforeDelete(id) — before any teardown:
       the same path for that one session, no quiet period, bounded at 10 s
```

- **Skips are visible, not only logged** (CROW-1395, CROW-1423). Every reason
  the collector skips a session is logged once, and also kept in memory as a
  structured note (`LogSyncSkipBoard`, restated on each sweep). With debug mode
  on, the sidebar's transcript glyph shows it as `skipped` with the reason, and
  `list-sessions` / `get-session` carry it under `recording.transcripts`. See
  [Configuration](configuration.md#telemetry-cleanup--ui).
- **Every harness, one artifact each** (CROW-1394). A work session's worktree
  is checked against every known agent's `logSources`, not only the session's
  `agentKind`: a session handed from Codex to Claude keeps its Codex label, and a
  `claude` label matches no registered agent. Each harness that left files
  uploads its own artifact under its own ledger key, and `agent_kind` names that
  harness. Codex, Cursor and Muse filter their shared stores by the worktree cwd,
  so attribution stays exact. Manager conversations are still shipped per
  conversation id (CROW-1382).
- **Upload on delete** (CROW-1394). A sweep sees only sessions that still exist,
  so a Manager deleted inside its quiet period, or a work session deleted between
  ticks, used to upload nothing. `deleteSession` now runs the collector for that
  session first, while its worktree, Manager identity dir and harness logs are on
  disk. Anything the ledger already has as `uploaded`/`skippedPermanent` is
  skipped, and the opt-in and gateway rules are unchanged. After 10 seconds the
  delete goes ahead regardless; an upload that failed or was still in flight is
  recorded `failedTransient` (reason `delete_timeout` for the latter) and the
  transcript stays on disk for `crow backfill upload`. The primary Manager is
  never uploaded.
- **Managers on the SDK runtime** (crow#1754). A Manager's transcript is found
  by conversation id in the folder its harness ran in. A Manager with an agent
  pane uses that pane's cwd. One without (on the SDK runtime, the default for
  new Managers since #1668) uses the folder its SDK runner works in, resolved by
  the same `ManagerIdentity.runtimeCwd` the runner uses: `{devRoot}/.crow/managers/<uuid>`
  for an extra Manager. Only with no pane and no configured development root
  is it skipped as `no-cwd`. Before this, every SDK Manager skipped with
  "Manager has no agent terminal", in the sweep and on delete.

- **Attribution** is by worktree-path match (`AppState.sessionIDs(forWorktreePath:)`),
  the same resolution the hook-event handler uses. Metadata attached as untrusted
  sidecar hints: session UUID (the `{sessionUID}`), name, status, `agentKind`,
  ticket URL/number, the PRODUCED PR URL/number (CROW-1115 — the PR Crow opened
  for the session's branch, resolved by `AppState.producedPR(for:)` from the
  `Crow-Session:` trailer attribution, falling back to the session's branch-matched
  `.pr` link; review sessions produce nothing and are excluded), repo, org goal.
  The server derives the *authoring principal* from the API key, never from these
  hints.
- **Lineage hints** (crow#1820), for work sessions and Manager conversations alike:
  - `crow_session_id`: the Crow session that owns the transcript. For a work
    session it equals the `{sessionUID}`. A Manager uploads each conversation
    under the conversation's own id, so this is what ties a Manager's
    conversations back to the Manager.
  - `parent_session_id`: the session that spawned the owning session
    (`parent_session_id` on `crow get-session`), sent only when it recorded
    one. It is an opaque id and nothing more: no content or metadata of the
    parent travels with it. The parent can belong to another workspace, whose
    uploads go to that workspace's Corveil org (a Manager tagged to workspace A
    can set up a session in workspace B), so a reader must not assume the
    parent's conversations are in the same org.

  With the flag off, neither is sent. `crow backfill upload` sends neither,
  because a historical transcript has no Crow session.
- **Upload** authenticates with the workspace operator's own Corveil API key
  (`Authorization: Bearer …`, resolved from an `op://…` reference via the same
  `GatewayResolver.opRead` the gateway uses). The server performs the
  object-storage upload — **no AWS credentials live on the laptop**.
- **Format**: gzip-compressed NDJSON, sent with `Content-Encoding: gzip`
  (CROW-1394; zlib via the `CZlib` system-library target, since Foundation has no
  gzip on Linux). Corveil's `CORVEIL_WORKER_ARTIFACT_MAX_BYTES` (8 MiB) applies to
  the body as sent, so `maxUploadBytes` (default 8,388,608) is measured on the
  compressed size. Transcripts compress about 5×; one is cut only if it is still
  over the cap once compressed — oldest lines kept, `truncated=true`. The ledger's
  `sha256`/`sizeBytes` describe the compressed body.

- **Gateway keys are redacted before upload** (CROW-1484). An agent that prints
  its environment or `settings.local.json` writes the gateway key into its own
  transcript. `TranscriptNormalizer.gzipForUpload`, the step the live collector,
  the per-conversation path and backfill all share, first runs
  `TranscriptRedactor`: the workspace's own key (the same key the upload
  authenticates with) is replaced wherever it appears, and so is anything shaped
  `sk-citadel-` plus 8 or more key characters, which catches other workspaces'
  and rotated keys. So are Corveil's other credentials, `crv_<kind>_` plus 16 or
  more characters (machine keys, run tokens), and every stored
  [machine key](dispatch.md#the-key-it-uses) by value. They all become `[REDACTED:gateway-key]`. The replacement has no
  quote or backslash, so every NDJSON line stays valid JSON. Redaction only
  covers the upload: the transcript on disk keeps what was printed, and a key
  that was printed also went out in later request bodies through the gateway, so
  it still needs rotating.

## Guarantees (acceptance)

- A completed session on an **opted-in** workspace has its transcript uploaded
  with correct Crow metadata.
- An **opted-out** workspace uploads nothing (per-workspace gate; default OFF).
- **No AWS credential** on the laptop (server-side upload).
- **Backfill is idempotent**: the on-disk ledger
  (`{devRoot}/.claude/logsync-ledger.json`) plus the server's write-once 409 mean
  a repeated sweep re-converges without re-uploading. The sweep visits every
  known session, so enabling the feature backfills existing on-disk history.
- **Upload failure never delays or fails a session**: the collector runs entirely
  off the session lifecycle; each upload retries once, then the ledger records the
  outcome (transient failures back off ~30 min).

## Write-once and quiescence

The server keys an artifact on `(session, harness, kind)` and rejects a second
upload with 409. So the collector uploads a session's transcript **once, when it
has gone quiescent** — terminal status (`completed`/`archived`) or no agent
activity within `quietPeriodMinutes` (default 30) — to avoid capturing a partial
transcript it could never replace. A Manager is never `completed`, so for it
quiescence is the only gate (apart from a delete).

"Activity" for an NDJSON transcript (Claude, Codex, Grok, Muse) is its **newest
timestamped entry** — the largest top-level `timestamp` near the end of the file
(`TranscriptActivity`), not the file's mtime (CROW-1449). A live Claude Code
process re-touches its idle transcript about once an hour without changing it,
and appends untimestamped metadata lines (`custom-title`, `permission-mode`, …)
long after the last turn. Keyed on the mtime, a long-lived Manager never went
quiet and never uploaded. The read is a bounded backward scan of the tail,
cached by size and mtime. A file with no timestamped line falls back to its
mtime. Cursor's SQLite store keeps the mtime of the store and its
`-wal`/`-shm` siblings, and OpenCode keys on its own sessions' newest write
time. The gateway verifier's "agent was active N ago" uses the same signal.

## Opt-in and controls (CROW-1070)

A workspace uploads its coding-session transcripts iff **both**:

1. its **"Upload session transcripts to Corveil"** checkbox is on
   (`WorkspaceInfo.uploadSessionLogs`, default `false`) — set in Settings →
   Workspaces or with `crow workspace edit --workspace NAME --upload-session-logs true`; **and**
2. the workspace has an **AI gateway** configured.

That is the whole opt-in. There is no separate global master switch, base URL or
API-key reference — CROW-1070 removed them. The upload **destination and
credential are the workspace's own gateway** (see below), so ticking the box on a
workspace that already routes its LLM traffic through Corveil is all it takes.

**Picking a Corveil org enables both at once (CROW-1124).** When a workspace's AI
gateway is set from the org dropdown (Settings → Workspaces, with a Corveil
connection), the derived gateway already carries that org's `x-citadel-api-key` —
the exact credential the upload reuses — so the daemon flips
`uploadSessionLogs` on in the same write. One org selection satisfies both
conditions; the checkbox stays user-editable, so a workspace can opt back out
without touching the gateway. A manual gateway edit never auto-enables it.

The remaining global block, `AppConfig.logSync`, holds only **behavior knobs** —
`retentionDays`, `quietPeriodMinutes`, `maxUploadBytes`. These are not credentials,
so unlike the pre-1070 block they are an ordinary, browser-editable config surface:
Settings → General → **Session logs**, or the (no-longer-local-only) `crow logsync`
CLI. See [cli-reference.md](cli-reference.md#session-log-sync-commands).

### Gateway reuse — destination and credential (the security invariant)

For an opted-in workspace, `LogSyncCollector.resolvedUpload(for:)` derives the
upload target **solely** from that workspace's local-only `gateway`:

- **Destination** = `{gateway.baseURL}/api/crow-sessions/{sessionUID}/artifacts`.
  The Corveil gateway `baseURL` is the Corveil host root (e.g. `https://corveil.io`
  — see [configuration.md](configuration.md#ai-gateway)), which is exactly where the
  REST artifact endpoint lives.
- **Credential** = the gateway's Corveil key. The collector looks it up
  case-insensitively, preferring `x-citadel-api-key` then `authorization` /
  `x-api-key` / `x-corveil-key` defensively, resolves an `op://…` reference the same
  way the gateway launch path does, and strips a leading `Bearer ` so
  `TranscriptUploader` can re-wrap the bare key as `Authorization: Bearer <key>`.
  Rotating an org's key (`corveil select-org --rotate`) rewrites that value in
  every gateway derived from it — Manager and workspace alike — in the same locked
  write that stores the new key, so the next upload authenticates with the fresh
  credential rather than the revoked one (CROW-1124).

**The invariant:** the destination and credential come only from the **local-only**
gateway — never from any browser-writable workspace field. A web-flippable field must
not be able to choose where a *credential-bearing* upload goes, or an authenticated
remote peer could redirect the workspace's Corveil key to a host it chose (an
exfiltration vector). `resolvedUpload` reads only the gateway; a workspace with no
gateway (or no resolvable key) returns `nil` and uploads nothing — a browser field
alone can never supply a destination. This is asserted in `LogSyncCollectorTests`
(`resolvedUploadComesFromTheGateway`, `noGatewayResolvesToNil`).

Why this is safe where the earlier design wasn't: the `crow gateway` config is itself
**local-only** (CROW-815 — it carries credentials, so the remote `/rpc` path refuses
it and only the local Unix socket can write it). Reusing it introduces **zero** new
exposure — it is the same local-only, already-trusted key going to the same Corveil
host that already receives the workspace's LLM traffic. The only thing a remote peer
gains from the browser-flippable checkbox is toggling one workspace's transcript
upload on/off, to the operator's own Corveil, with a credential it can neither see
nor change.

### Decisions recorded here (CROW-1070)

1. **Dropped the global `logSync.enabled` master switch.** A ticked checkbox plus a
   configured gateway is the only gate. The old switch was the "check the box and
   nothing happens" foot-gun (uploads also required a separate `crow logsync set
   --enabled true`), so removing it is the fix, not a regression.
2. **The behavior knobs (`retentionDays`/`quietPeriodMinutes`/`maxUploadBytes`) moved
   to the web Settings UI** (General → Session logs) as well as the CLI, since they
   carry no credential. A slim, no-longer-local-only `crow logsync get/set` stays for
   control-plane parity (ADR 0016) and headless hosts.
3. **Migration.** A legacy opt-in via `crow logsync set --add-workspace` (the removed
   `logSync.enabledWorkspaces` list) is carried over on first boot by
   `LogSyncMigration` / `ConfigStore.migrateLogSyncAtBoot` — a listed workspace's
   `uploadSessionLogs` is set (only when the legacy master switch was on, so a
   workspace that uploaded nothing before keeps uploading nothing). The removed keys
   (`enabled`/`baseURL`/`apiKeyRef`/`enabledWorkspaces`) drop on the re-encode, so the
   migration is idempotent. A legacy workspace with no gateway simply needs a gateway
   configured before it uploads — that reuse is now the point.

## Machine identity and heartbeat (crow#1821)

Corveil can tell which machine a session ran on. Each install of Crow has a
**machine id**, and while the `machines.identity` [trial flag](trial-flags.md)
is on, crowd registers the machine with Corveil and every upload carries the id.
The flag is off by default.

**The id.** `machine.json` in Application Support (beside `store.json`, mode
0600) holds `{machine_id, hw, label}`. `machine_id` is a UUID crowd minted on
this machine. `hw` is the SHA-256 of the platform UUID (`IOPlatformUUID` on
macOS, `/etc/machine-id` on Linux). Only that hash is stored, and neither the
hash nor the platform UUID is ever sent. On every start crowd compares `hw`
with this machine's hash. A mismatch means the file was copied from another
machine (Migration Assistant, a copied Application Support folder), so crowd
mints a new id, drops the copied label and logs the change. The file and the id
exist whether or not the flag is on; with the flag off nothing leaves the
machine. The OAuth client id from [Corveil Connect](configuration.md#corveil-connection-first-class)
is not used: it changes on every reconnect, travels with `config.json`, and
doesn't exist for a hand-entered key.

The hardware check has two gaps. If the platform UUID couldn't be read when the
id was minted, `hw` is empty, and the first machine that reads one adopts the
id: a `machine.json` copied from such a machine keeps its id on the new
hardware. And Linux machines cloned from one image share `/etc/machine-id`, so
crowd can't tell them apart: if the image already holds a `machine.json`, every
clone keeps its id. Give each clone its own machine id
(`systemd-machine-id-setup`) and delete `machine.json` from the image before
crowd first starts there. Neither gap sends the hash anywhere, and Corveil
refuses (409) an id that another member of the org already registered.

When `machine.json` can't be written (a read-only or full disk), crowd uses the
id it just minted for this run and logs `[machine] could not write …`. Nothing
on disk remembers it, so the next start mints another, and Corveil sees a new
machine after each restart until the file can be written.

**The label** is the short host name until `crow machine label "<name>"` sets
one (at most 200 bytes, no control characters); `crow machine label --clear`
goes back to the host name. Setting it is local-only.

**The heartbeat.** Every 30 s, crowd sends `PUT {base}/api/crow/machines/{machine_id}`
to each distinct Corveil destination: the `(base URL, key)` of each workspace
with `uploadSessionLogs` on, resolved exactly as an upload resolves it (the
workspace's local-only gateway, [above](#gateway-reuse--destination-and-credential-the-security-invariant)).
Two workspaces on one gateway are one destination; two org keys on one base URL
are two, because Corveil keeps a registry per org. The body:

```json
{
  "label": "Mac-mini",
  "os": "macOS 26.2.0",
  "arch": "arm64",
  "crow_version": "1.2.3+abc1234",
  "always_on": true,
  "capabilities": {
    "workspaces": ["RadiusMethod"],
    "agent_kinds": ["claude-code", "codex"]
  }
}
```

`always_on` is true when the machine has no battery. `workspaces` lists only
that destination's opted-in workspaces, and `agent_kinds` the agents installed
on this machine (at most 64 and 16). A workspace name over 128 UTF-8 bytes, or
an agent kind over 64, is left out, because Corveil refuses the whole heartbeat
for one such entry. crowd logs which ones once (`[machine] heartbeat to … leaves
out …`). The key goes in `Authorization: Bearer`,
as for uploads, and never into a log line: every heartbeat log line is redacted
against every key crowd holds.

While the `machines.tailnet` trial flag is on too, the body also has `web_url`,
this machine's own Crow on your tailnet (`https://mac-mini.example.ts.net`).
Corveil shows it only to the machine's owner. It is left out, and Corveil
forgets it, while `tailscale serve` sends nothing to crowd
([docs](tailnet.md#the-address-in-corveil)).

- **Failures back off**: 60 s after the first, doubling to 15 minutes, and back
  to 30 s after a success.
- **`feature_disabled` pauses the destination.** Corveil answers 404 (or 403)
  with error type `feature_disabled` when its machine registry is off for the
  key's org. crowd logs it once and sends one check an hour there, so an org
  that turns the registry on reaches running machines within the hour. The
  pause lifts at once when the flag (a new `crow flag on machines.identity`) or
  that destination's own workspaces' config changes, or crowd restarts.
  Editing another org's workspace lifts nothing here. A 409 (another member of the
  org already registered this id) pauses with no hourly check, since the id
  won't change hands on its own.
- **Flag off** sends nothing and forgets the destinations. A `config.json` that
  can't be read (caught mid-write) is not off: that pass sends nothing, keeps
  every pause and backoff, and looks again in 5 s.
- An `op://` key is read once per reference, not every 30 s, and kept until
  the gateway it serves answers 401 to it (whether the vault item holds the
  bare key or `Bearer ` and the key): then that reference is read again,
  so a key rotated in the vault behind the same reference is picked up without
  a restart, and the old key is used until the read replaces it, so the
  gateway keeps its backoff. Only that one: another gateway's key is never read again because
  of it, and a read that fails (1Password locked, say) never drops a key read
  before, so one gateway's revoked key or locked vault leaves every other
  gateway's heartbeat alone. A reference that fails to resolve is retried
  every 5 minutes (a gateway with no Corveil key header isn't: it never will
  resolve). Each reference is read in its own background task, off the
  heartbeat's actor, and its pass doesn't wait for the reads: `crow machine
  show` answers, and the other gateways' references are read and their
  heartbeats go out, while an `op read` waits out its timeout.

**Uploads.** While the flag is on, each transcript upload (live, before a
delete, and `crow backfill upload`) adds `machine_id=<id>` to its query. Corveil
records it only when it names one of the uploader's own registered machines,
and accepts the transcript either way.

**Where to look.** `crow machine show` prints the id, the label, whether the
flag is on, and each destination's `last_ok_at`, `last_error`, `paused` and
`next_attempt_at`. Settings → Integrations → This machine shows the same, and
renames the machine from a local browser.

**The trial.** `machines.identity` is a one-week trial owned by `dhilgaertner`.
Its metric: of the session-log uploads that carry a `machine_id`, the share
Corveil links to a registered machine, and heartbeat failures per day (each failure is one `[machine] heartbeat to … failed`
line in crowd's log). The `machines.*` flags that follow need this one on.

## Live state (crow#1825)

Corveil's Crows page shows what every machine's sessions are doing right now.
While the `machines.fleet` [trial flag](trial-flags.md) is on, crowd sends each
Corveil destination a snapshot of its sessions within 15 s of a change. The flag
is off by default and needs `machines.identity` on, since the snapshot is filed
under the machine id.

**The opt-in.** The destinations are the heartbeat's: the `(base URL, key)` of
each workspace with `uploadSessionLogs` on, resolved as an upload resolves it.
Each destination gets only its own workspaces' sessions, by log sync's rule:

- a work, review or job session belongs to the workspace folder its worktree
  sits in under the development root (matched case-insensitively against the
  configured workspaces);
- an extra Manager belongs to the workspace it is tagged with.

The primary Manager, an untagged Manager, a session under `crow-reviews/`, and
every session of a workspace that doesn't upload session logs go nowhere. Two
workspaces on one gateway share a destination and one snapshot. Use one key per
org: two keys for the same org at one base URL are two destinations, and since
Corveil reads a session missing from a snapshot as ended, each would end the
other's sessions.

**The request.** `PUT {base}/api/crow/machines/{machine_id}/sessions`, the key
in `Authorization: Bearer`. The whole snapshot each time:

```json
{
  "sessions": [
    {
      "session_uid": "1A2B3C4D-…",
      "name": "crow-1825-live-state-push",
      "kind": "work",
      "status": "active",
      "agent_kind": "claude-code",
      "activity": "needs_approval",
      "stuck_reasons": ["waiting_on_input"],
      "ticket_url": "https://github.com/corveil/crow/issues/1825",
      "pr_url": "https://github.com/corveil/crow/pull/1900",
      "repo": "corveil/crow",
      "workspace": "RadiusMethod",
      "parent_session_uid": "…",
      "working_since": "2026-12-21T15:02:11Z",
      "last_activity_at": "2026-12-21T15:09:40Z",
      "pending_request": {
        "kind": "command",
        "title": "Run the daemon tests",
        "options": [{"label": "Yes", "recommended": true}, {"label": "No", "recommended": false}],
        "grants": [{"tool": "Bash", "target": "swift test --package-path Packages/CrowDaemon"}]
      },
      "doing_now": "Running the fleet push tests"
    }
  ],
  "pages": [{"title": "Backlog brief", "url": "https://claude.ai/…", "waiting": 3}],
  "reviews": [{"url": "https://github.com/…/pull/12", "title": "…", "repo": "owner/repo", "requested_at": "2026-12-21T14:00:00Z"}]
}
```

Per session:

| Field | What it is |
|---|---|
| `session_uid` | Crow's session id, the same one session-log uploads carry |
| `name`, `kind`, `status`, `agent_kind` | as `crow list-sessions` has them |
| `activity` | `working`, `waiting_input`, `needs_approval`, `idle` or `done` (below) |
| `stuck_reasons` | the reasons `list_stuck_sessions` gives: `waiting_on_input`, `idle_too_long` (an hour), `checks_failing`, `auto_merge_stuck`, `auto_rebase_stuck`; empty once done. Left out while crowd hasn't worked out one of the PR's reasons since it started (below) |
| `ticket_url`, `pr_url`, `repo` | the session's ticket, its PR (the live PR link, else its `pr` link) and repo |
| `workspace` | the workspace the opt-in matched |
| `parent_session_uid` | the session that spawned it, if any |
| `working_since` | while working: when the turn started |
| `last_activity_at` | the latest of the last prompt, turn start, turn end and request |
| `pending_request.kind` | while it waits: `user_input`, `command`, `file_change`, `file_read`, `mcp_elicitation` or `permission` |
| `pending_request.title`, `.options`, `.grants` | content: the question or what the tool would do, its options (the recommended one marked), and each tool with its target (a command, a file, a URL) |
| `doing_now` | content: what an SDK session says it is doing |

A field with no value is left out. `activity` is `done` for a completed or
archived session; `needs_approval` or `waiting_input` while the agent waits on a
person (a question or a form is input, anything else an approval; with no
request in hand, a permission prompt is an approval and anything else input);
`working` while a turn runs; `idle` otherwise. A request whose agent exited is
not sent.

`pages` lists the decision pages the sent sessions registered (`crow page`),
each with its title, URL and the number of items waiting on a person (at most
100). `reviews` lists the PRs in the destination's workspaces' repos that wait
on this user's review (`crow list-reviews`), with URL, title, repo and when the
review was requested (at most 200). Either section is left out when crowd
couldn't read it; Corveil ignores the sections it doesn't store.

**Just after a start.** crowd keeps the reviews, each PR's status and its merge
and rebase verdicts in memory only, so after a start it works them out again.
Corveil keeps what it last had for anything left out, and takes an empty list as
final: nothing is stuck, or every review is done. So crowd leaves out:

- `reviews`, until a board poll has read them;
- an open session's `stuck_reasons`, until each reason its PR can give has been
  worked out once: the checks with the first poll that reads the PR, the merge
  and rebase verdicts when an attempt ends in one, which can be some polls
  later. A reason that is already in the list needs no waiting for.

Each reason is waited for once per start, so a later attempt doesn't hold back
what else changes on the PR, and for at most 10 minutes after the PR was read,
since some never come: a merge GitHub keeps refusing, or a review Crow stopped
prompting about with no agent running. A PR crowd can't read (deleted, no
access, or a GitLab MR on a crowd with no GitHub workspace) keeps its session's
`stuck_reasons` out until the session is done; `activity` and
`pending_request` are still sent.

**Scrubbing.** Every string in the snapshot goes through the `ActivityScrubber`
the MCP tools use, with every destination's key added: a gateway key anywhere is
redacted, the session's worktree path reads `<worktree>`, and the home directory
reads `~`. No key reaches a log line either.

**When.**

- After a change (`EventHub`'s `changed` frame: a store write, an SDK session's
  status, the board poll), at most one snapshot per 15 s. A destination whose
  body didn't change since Corveil last took it is skipped.
- Every 5 minutes anyway, as a keep-alive. Corveil shows a machine's sessions
  as stale after 11 minutes without a snapshot.
- A failure backs off as the heartbeat does (60 s, doubling to 15 minutes); a
  401 has the keys read again. `feature_disabled` (the Crows page is off for the
  key's org) pauses the destination, logged once, with one check an hour; a flag
  or workspace change lifts it.
- A pass that can't read the sessions sends nothing, rather than a snapshot that
  would end them all. With the flag off nothing is sent; Corveil lets the last
  snapshot go stale.

**Caps.** Corveil takes at most 300 sessions and 256 KB. Over that, crowd drops
the content fields first (every session's `doing_now` and the request's title,
options and grants; the request's `kind` stays), then `pages` and `reviews`,
then the sessions that need a person least (`done`, then `idle`, then
`working`). It logs once what it dropped.

**Look before it goes.** `crow machine fleet-preview [--destination <base URL>]
[--workspace <name>]` prints exactly the body the next push to that destination
would send, and sends nothing. It works with the flag off, so you can read it
before turning the flag on. `crow machine show` has a `fleet` block with each
destination's `last_ok_at`, `last_error`, `paused`, `sessions_sent` and
`content_dropped`.

**The trial.** `machines.fleet` is a trial owned by `dgershman`. Its metric: on
how many days of the trial someone opened Corveil's Crows page.

## Depends on

- The artifact contract + upload endpoint, [#2426](https://github.com/corveil/corveil/issues/2426)
  (`POST /api/crow-sessions/{sessionUID}/artifacts`).
- `docs/agent-harness-matrix.md`, ADR 0014 / 0015.

## See also

- [dispatch.md](dispatch.md) — sending a session to another of your
  machines through the same Corveil destinations (crow#1824).
- [harness-transcript-locations.md](harness-transcript-locations.md) — the
  verified **on-disk transcript location** per harness (CROW-1090): the input this
  collector's `logSources` overrides are built from, including the leads and
  open questions feeding the CROW-1089 fan-out (#1095–#1099).
- [session-backfill.md](session-backfill.md) — the **historical** backfill
  ([CROW-1075](https://github.com/corveil/crow/issues/1075)): a user-initiated
  reconciliation of the on-disk transcripts this session-centric collector never
  reaches (reaped or ad-hoc sessions), reusing this same upload path.
