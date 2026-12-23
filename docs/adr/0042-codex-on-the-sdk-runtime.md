# 0042 — Codex joins the SDK runtime through a per-session `codex app-server`

- **Status:** Accepted. Amended by crow#1875 (sign-in, reviews, Managers and jobs) and crow#1931 (0.180.0 re-check, MCP task progress).
- **Date:** 2026-12-21
- **Deciders:** Crow maintainers

## Context

[ADR 0035](./0035-sdk-runtime-for-claude-sessions.md) put Claude sessions on Crow's SDK runtime: a detached runner per session, typed events in crowd's store, and a view that renders them. It ran Claude only in v1, and said other harnesses "may join later through ACP or Codex's app-server, emitting the same contract", in a follow-up issue. [ADR 0015](./0015-harness-capability-tiers.md) then froze the terminal tier, so Codex stays a terminal harness until it runs on that contract.

Epic [crow#1866](https://github.com/corveil/crow/issues/1866) moves Codex onto the contract by driving `codex app-server`, Codex's JSON-RPC protocol for rich clients. T3 Code already does this beside Claude on the Agent SDK ([pingdotgg/t3code](https://github.com/pingdotgg/t3code) at `92faad2271`, MIT). Paths below that start `t3code:` are in that repo. The epic's other tickets (T2–T9) all depend on the same handful of choices. This ADR makes those choices before any code lands, so the tickets don't each make them differently.

Four facts shape the choices:

- **The matrix's objection is to the daemon.** [`docs/agent-harness-matrix.md`](../agent-harness-matrix.md#remote-control) rejects `codex app-server daemon` because it is a machine-global singleton on a fixed control socket, with no per-session scoping. A stdio `codex app-server` started as a child process has no socket and no state beyond `CODEX_HOME`, which every terminal Codex session already shares.
- **Codex selects threads by model provider.** [ADR 0030](./0030-codex-through-the-workspace-gateway.md) found this for `resume --last`. From 0.169.0 a resume also refuses a thread whose saved provider isn't configured (CROW-1521).
- **Codex 0.175.0 changed two defaults** ([#1674](https://github.com/corveil/crow/issues/1674)). `-c` now takes only a frozen list of legacy keys. And `auto_review` became the default approver for eligible OpenAI-provider sessions. The note #1674 left on [#1636](https://github.com/corveil/crow/issues/1636) asks for both to be decided here.
- **T3 Code shows a design that works**, with choices Crow can't take as they are. It runs one shared app-server per provider instance, with a frame router to tell threads apart (`t3code:apps/server/src/orchestration-v2/Adapters/CodexAdapter.ts:2079-2082`). Its mode table is at `CodexAdapter.ts:829-877`. Its version policy (`t3code:apps/server/src/provider/model-manifest.json:4-14`) accepts 0.156.0 and newer, and its managed install pins 0.166.0 (`t3code:apps/server/src/provider/CodexInstallation.ts:80`). Its instructions go in as `additionalContext`, at most 4,000 bytes per entry (`t3code:apps/server/src/provider/CodexDeveloperInstructions.ts:11-12`, `:42-66`).

### The probe

The decisions were checked against **Codex 0.179.0**, the latest stable (released 2026-12-17). The operator's own `codex` couldn't run, because its npm package (0.130.0) was missing its platform binary, so it was left as it was. The probe used the official `codex-aarch64-apple-darwin.tar.gz` release asset instead, after checking its SHA-256 against the release's digest. It ran from a scratch folder on macOS arm64, with `CODEX_HOME` set to an empty scratch directory. A Node script drove `codex app-server` over stdio, with `experimentalApi` on. The thread's model provider pointed at a mock Responses API on 127.0.0.1, so turns, tool calls and approvals ran end to end with no sign-in and no call to OpenAI. A second round, run the same day for PR #1887's review, added the sandbox rows and the capability rows, with a scratch `config.toml` holding a `[sandbox_workspace_write]` table.

| Question | What 0.179.0 did |
|---|---|
| Per-thread provider | `thread/start` with `config: {model_provider: "crow-corveil", "model_providers.crow-corveil": {…}}` sent every model request to the mock. No `-c` was needed. |
| Gateway headers | `env_http_headers` read `CROW_CORVEIL_GATEWAY_KEY` and `CROW_GATEWAY_CROW_SESSION` from the app-server's own environment. Every request carried `X-Corveil-Key`, `X-Crow-Session` and `X-Corveil-Upstream`. The `originator` header and User-Agent come from `initialize`'s `clientInfo.name`. |
| The key in commands | **Leaked.** A shell command printed `CROW_CORVEIL_GATEWAY_KEY` (a fake key). With `shell_environment_policy.exclude: ["CROW_CORVEIL_GATEWAY_KEY"]` in the thread's `config`, it didn't, and `CROW_SESSION_ID` still reached the command. |
| `plan` row | `printenv` asked the client (`item/commandExecution/requestApproval`). |
| `default` row | A `touch` outside the workspace, with `sandbox_permissions: require_escalated`, asked the client. |
| `auto` row | The same escalation went to Codex's auto-review (`item/autoApprovalReview/started`, `…/completed`), never to the client. Its review call used the thread's provider. When the review failed, the command was declined. |
| `dontAsk` row | The same escalation was declined with no request. |
| Default reviewer | `thread/start` with `crow-corveil` and no sign-in reported `approvalsReviewer: user`. Whether a signed-in OpenAI-provider session defaults to `auto_review` couldn't be checked without signing in. The per-turn pin (decision 4) makes it moot. |
| `additionalContext` | Experimental: it appears in the schema only with `generate-json-schema --experimental`. Each entry reached the model as one developer message, `<key>value</key>`, in key order, and was sent once, not again on later turns. Entries of 6 KB and 20 KB were not cut, with an unknown model or with one Codex knows (`gpt-6.3-astra`). The entry was still in the input after `thread/compact/start`. `turn/steer` accepts it too. |
| `-c` | `-c bogus_key_xyz=1` was refused at startup. `thread_unload_delay_secs` is on the frozen list (`codex-rs/utils/cli/src/legacy_fields.rs` at `rust-v0.179.0`). |
| Writer lock | A second app-server process asked to `thread/resume` a thread the first held, and got *"thread … already has an active writer"*. |
| Resume | In a fresh process, `thread/resume` without the provider entry failed (`modelProviderNotConfigured`). It failed the same way with `modelProvider: "openai"`. With the entry, every turn id and item id came back unchanged. A command the auto-review declined was missing from the resumed history. |
| Lifecycle | The app-server exited (code 0) about 30 ms after its stdin closed. |
| Sign-in | `account/read`, signed out: `{"account": null, "requiresOpenaiAuth": true}`. |
| Sandbox on load | A `thread/start` with `sandbox: "workspace-write"` took the user's `[sandbox_workspace_write]`: `networkAccess: true` and the configured `writableRoots`. With `sandbox: "read-only"` it took neither. `config/read` returns that table. |
| Sandbox on a turn | A turn with a bare `{type: "workspaceWrite"}` blocked a loopback HTTP request that the user's `network_access = true` allows. The same turn with `networkAccess: true` let it through. Writable roots couldn't be told apart this way, because the scratch folder sits under `/tmp`, which `workspaceWrite` can write by default. |
| Streaming | A reasoning summary and the message text arrived as `item/reasoning/summaryTextDelta` and `item/agentMessage/delta`. |
| File change | `apply_patch` run through `exec_command` became a `fileChange` item. Writing outside the writable roots asked the client (`item/fileChange/requestApproval`). |
| Steer, interrupt | `turn/steer` with `expectedTurnId` was accepted mid-turn. `turn/interrupt` ended the turn as `interrupted`. |

The probe didn't cover live model behaviour, signing in, Linux, or any version but 0.179.0 (0.180.0 is below). Gates below 0.179.0 come from T3 Code's code and from Crow's matrix, as cited.

### Re-checked on 0.180.0

[crow#1931](https://github.com/corveil/crow/issues/1931) repeated the probe on **Codex 0.180.0** on 2026-12-23: the official macOS arm64 release asset, its SHA-256 checked, with a scratch `CODEX_HOME`, a mock Responses API and no sign-in. **Every row re-checked holds, so no decision changes and the floor stays 0.171.0.**

- **By a raw client:** the per-thread provider, the key in commands (leaked without the exclude, hidden with it), the `plan`, `default`, `auto` and `dontAsk` rows, the default reviewer, `additionalContext` (one developer message per entry, 20 KB uncut, kept through a compaction), `-c`, the writer lock, resume, lifecycle, signed-out `account/read`, and the sandbox on a load and on a turn.
- **By recording the runner's scenarios again:** the gateway headers, streaming, file changes, steer and interrupt, and everything else in `fixtures/codex/runner/`. Each gave the events of its 0.171.0 golden, and every frame fits the schema vendored at 0.171.0.
- **Not re-checked:** a resume after the auto-review declined a command (whether it is still missing from the history), `turn/steer` with `additionalContext`, and a signed-in session.
- **Questions moved, and still work.** Since [openai/codex#65952](https://github.com/openai/codex/pull/65952) (already in 0.179.0) the model reaches `request_user_input` through code mode as `message_user__request_user_input`. The request Codex sends Crow is the same, and the recorder now calls the tool either way. Codex also offers `request_user_input_async`, which asks without waiting: it arrives as an agent message with its options as text, not as a request, so it shows in the timeline and not in the Inbox, and the reply is an ordinary message.
- **`auto_review` by default** for eligible workspace-write sessions ([openai/codex#68884](https://github.com/openai/codex/pull/68884)) changes nothing here: every load and turn pins the reviewer (decision 4).

## Decision

**A Codex session on the SDK runtime runs one `codex app-server` over stdio, as a child of that session's detached runner. The runner maps Codex's notifications and requests onto ADR 0035's event contract.** Codex 0.171.0 or newer is required. Nothing goes through `-c` or `config.toml`. Terminal Codex sessions don't change here; the gateway-key leak the probe found on their path is [#1888](https://github.com/corveil/crow/issues/1888).

### 1. Process model

One `codex app-server` per SDK session. The session's detached runner ([ADR 0035](./0035-sdk-runtime-for-claude-sessions.md), **Process**) spawns it over stdio, in the session's worktree. One process holds the session's thread, plus any subagent threads Codex starts under it, each naming its `parentThreadId` ([#1870](https://github.com/corveil/crow/issues/1870) links them). Force stop kills the runner's process group, and the app-server with it. If the runner dies some other way, the app-server sees its stdin close and exits.

Crow doesn't take T3 Code's one shared server, for three reasons:

- **It fits the runner.** Restart, reconnect, Force stop and the flip already work per session. A shared server would need its own supervisor, and a router to send each frame to its session (T3's `makeCodexProtocolThreadRouter`).
- **The environment is per session.** The gateway's headers come from `env_http_headers`, which name variables in the app-server's environment, and `CROW_SESSION_ID` reaches commands the same way. A shared server has one environment, which is why T3 puts its thread id in each thread's `shell_environment_policy.set`.
- **A crash stays in one session.**

The cost is one Codex process per session, as a terminal Codex session runs today. Codex holds a writer lock on each thread across processes, so only one process can own a thread. That backs ADR 0035's rule that only one runtime owns a conversation at a time. The probe checked this between two app-server processes only. A terminal `codex` that resumes the thread while the runner holds it should meet the same lock.

The runner doesn't set `thread_unload_delay_secs`. It keeps an idle thread loaded on a shared server after its last client leaves. With one thread per process, the thread unloads when the process exits.

### 2. Version floor

**Refuse below Codex 0.171.0 and recommend the latest.** crowd's host check (`crow agents runtime-status`, [#1875](https://github.com/corveil/crow/issues/1875)) reports an older `codex` as not ready, and the client refuses it at `initialize`, so no Codex session starts on the SDK runtime. At or above the floor a session starts. What a newer Codex adds reaches the runner through the client's tolerant decoding.

**The vendored schema follows the floor, not the newest probed version.** The client already keeps this rule (`Packages/CrowDaemon/agent-runtime/vendor/codex-app-server-protocol/README.md`). Vendoring at the floor means every frame the runner sends is one that every accepted Codex reads. 0.180.0 is the newest version probed, not the schema's tag. The runner sends `additionalContext`, which Codex's published schema leaves out, so the floor's schema is made with `--experimental` from a Codex binary at that tag (`scripts/refresh-codex-schemas.mjs --codex <path> --experimental`).

**The code is behind this decision.** The client merged in #1883 refuses below 0.166.0 (`CODEX_VERSION_FLOOR`, `codex-app-server.mjs:65`), and vendors `rust-v0.166.0` without experimental fields. That was the floor this ticket suggested. [#1870](https://github.com/corveil/crow/issues/1870), the first ticket whose runner sends `additionalContext`, moves the floor to 0.171.0 and vendors the schema at `rust-v0.171.0` with `--experimental` before it does. Until then nothing calls the client. [#1884](https://github.com/corveil/crow/issues/1884) records its transcripts from a Codex at or above that floor.

The ticket suggested 0.166.0, the floor Crow's terminal Auto-review already uses. 0.171.0 is higher for two reasons:

- **Compaction keeps the brief.** Below 0.171, compaction drops `additionalContext` (T3 Code, `CodexAdapter.ts:2490-2495`). The runner would have to inject the brief again after every compaction, as T3 does with `thread/inject_items`, gated by version.
- **There is one resume behaviour to code against.** From 0.169.0, a resume validates the thread's saved provider.

The cost is an update for an operator still on 0.166–0.170. 0.171.0 shipped on 2026-11-20.

The gates found:

| Codex | Change | Effect on this runtime |
|---|---|---|
| 0.166.0 | Terminal launches honour the Auto-review `-c` keys (`CodexVersionProbe.minimumAutoReviewVersion`) | None. Terminal reviews only. |
| 0.168.0 / 0.169.0 | A resume can't change the thread's provider, and fails when its saved provider isn't configured (CROW-1521) | Below the floor. Decision 3 always sends the saved provider. |
| 0.171.0 | Compaction keeps `additionalContext` (T3 Code) | **The floor.** |
| 0.175.0 | `-c` frozen to legacy keys (openai/codex#65357). `approvals_reviewer` defaults to `auto_review` for eligible OpenAI-provider sessions (openai/codex#65236) | No `-c` (decision 3). The reviewer is pinned on every turn (decision 4). |
| 0.179.0 | Probed. `turn/steer` accepts `additionalContext` | None. The schema stays at the floor's tag. |
| 0.180.0 | Re-checked: every row repeated holds. An MCP task's status messages arrive as `item/mcpToolCall/progress` | The newest version checked. The call's `progress` carries the newest message while it runs (crow#1931). Below 0.180.0 there is none, so nothing is gated. |

### 3. How config reaches Codex

**No `-c`, and no edits to `config.toml`.** The runner launches `codex app-server` with no config flags. Per-thread settings go in the `config` map of `thread/start` and `thread/resume`:

- **The gateway.** When the session's gateway routes Codex ([ADR 0030](./0030-codex-through-the-workspace-gateway.md)), `model_provider: "crow-corveil"` and a `model_providers.crow-corveil` entry with ADR 0030's fields. Those are `base_url`, `wire_api: "responses"`, `requires_openai_auth: true`, `http_headers.X-Corveil-Upstream`, and `env_http_headers` naming `CROW_CORVEIL_GATEWAY_KEY`, `CROW_GATEWAY_CROW_VERSION` and `CROW_GATEWAY_CROW_SESSION`. The runner sets those variables in the app-server's environment. The config holds only their names, never the key.
- **Keeping the key out of commands.** `shell_environment_policy.exclude` names `CROW_CORVEIL_GATEWAY_KEY`, because 0.179.0 passes the app-server's whole environment to the commands it runs (see the probe). The runner adds to the user's own list, read through `config/read`, and never replaces it. Any secret Crow later puts in that environment goes on the list too.
- **Crow's own MCP servers** go in as `mcp_servers.<name>` entries when Crow has one for Codex. It has none yet: the SDK view's `show_component` isn't offered to Codex, and the Codex capability set has `components` off. The user's own servers in `config.toml` load as they do in a terminal session.
- **Features.** A Codex feature the runner depends on goes in as `features.<name>`. None is needed yet.

**A resume carries the provider the thread was recorded under.** Codex refuses a resume whose saved provider isn't configured, and refuses to switch it (see the probe). The runner keeps the thread's provider, from `thread/start`'s `modelProvider`, and sends the same entry on every `thread/resume`. Suppose the workspace's gateway stops routing Codex after a thread was recorded under `crow-corveil`. Then that thread can't resume. The runner reports that, and doesn't quietly start a new thread. What the operator does next belongs to T6 and T8. T8 ([#1874](https://github.com/corveil/crow/issues/1874)) checks before it moves a session: `set-runtime` reads the thread's rollout and refuses, with nothing changed, a thread recorded under another provider than the one both runtimes pick for the session now (`crow-corveil` when its gateway routes Codex, else `config.toml`'s).

**`auto` upstream asks Codex, not `auth.json`.** For a terminal launch, ADR 0030's `codexUpstream: auto` reads `auth_mode` from `$CODEX_HOME/auth.json`. On this runtime the runner calls `account/read` before `thread/start`. `chatgpt` maps to `chatgpt_codex`, and `apiKey` to `openai_api`. Signed out, or anything else, falls back to `chatgpt_codex`, as on the terminal path.

### 4. Permission modes

Crow's five modes (`AgentRuntimePermissionMode`, `Packages/CrowEngine/Sources/CrowEngine/AgentRuntimeControl.swift:402`) map to an approval policy, a reviewer and a sandbox:

| Crow mode | `approvalPolicy` | `approvalsReviewer` | `sandboxPolicy` |
|---|---|---|---|
| `plan` | `untrusted` | `user` | `readOnly` |
| `default` | `on-request` | `user` | `workspaceWrite` |
| `acceptEdits` | `on-request` | `user` | `workspaceWrite` |
| `auto` | `on-request` | `auto_review` | `workspaceWrite` |
| `dontAsk` | `never` | `user` | `workspaceWrite` |

- **Sent on every turn.** The row goes on every `turn/start`. Changing the mode mid-session takes effect on the next one, which applies it "for this turn and subsequent turns".
- **A load is always read-only.** `thread/start` and `thread/resume` carry the mode's `approvalPolicy` and `approvalsReviewer`, and `sandbox: "read-only"` whatever the mode. A load takes only a sandbox mode's name. Codex fills in the details from the user's config, so a `workspace-write` load can be wider than the turn's policy: the probe's load took the user's network access and writable roots. Read-only is the narrowest sandbox, so a turn Codex starts by itself on load, before the runner's first `turn/start`, never gets more than its mode allows. T3 Code loads the same way (`codexLoadPermissions` in `CodexAdapter.ts`).
- **The user's sandbox settings apply.** The turn's `workspaceWrite` policy carries the user's own `[sandbox_workspace_write]` settings (`writable_roots`, `network_access`, `exclude_slash_tmp`, `exclude_tmpdir_env_var`), read through `config/read`. An SDK session then gets the access a terminal Codex session in `workspace-write` gets, and no more. A bare `workspaceWrite` would drop them, since omitted fields default to no network and no extra roots (`SandboxPolicyDeserialize` in `codex-rs/app-server-protocol/src/protocol/v2/permissions.rs` at `rust-v0.179.0`). The probe saw that for network access. That matters most in `dontAsk`, where a command that needs either is declined without asking.
- **`approvalsReviewer: user` everywhere but `auto`.** Since 0.175.0 Codex may choose `auto_review` by default. Pinning `user` keeps approvals in the SDK view, where Crow answers them as requests. In `auto`, Codex's own reviewer decides. Its model calls go through the thread's provider, so a gateway logs them, and a review that fails declines the action.
- **`never` only for `dontAsk`.** T3 Code avoids `never` because it "also rejects browser and app access prompts" (`CodexAdapter.ts:861`). Rejecting without asking is what `dontAsk` means.
- **`acceptEdits` and `default` are one row.** With `workspaceWrite`, an edit inside the worktree asks in neither, so the two modes behave alike on Codex.
- **Never `dangerFullAccess`**, and never a granular policy with every ask switched off. Crow never passes bypass flags today, and this runtime won't start to.
- **Reviews, jobs and Managers need no rows of their own.** They start in `auto` or `default` (`AgentRuntimeControl.swift:415-433`). Whether `plan` should also set Codex's experimental `collaborationMode` belongs to [#1639](https://github.com/corveil/crow/issues/1639).

### 5. Instructions

- **`AGENTS.md` stays as today.** Codex reads it itself.
- **Crow's runtime brief goes as `additionalContext` on `turn/start`.** That is the question brief and the session facts. Each entry has kind `application` and holds at most 4,000 bytes of UTF-8. Keys are numbered (`crow_brief_01`, `crow_brief_02`, …) because Codex sends entries in key order. A map replaces the whole set when Codex delivers it, so the runner sends the brief on the first turn and again only when it changes.
- **The 4,000-byte cap stays.** T3 Code found that Codex cuts longer values. The probe didn't reproduce that on 0.179.0 at 20 KB, but the cap costs nothing and holds on every version in range.
- **The runner doesn't use steering for the brief.** `turn/steer` accepts `additionalContext` on 0.179.0, but T3 Code's comments say an older one didn't. A brief that changes mid-turn waits for the next `turn/start`.
- **This depends on Codex's experimental API.** `additionalContext` works only after `initialize` with `capabilities.experimentalApi: true` (decision 7).
- **Not `developerInstructions`.** It is fixed when the thread loads, and a collaboration mode's text overrides it (`CodexDeveloperInstructions.ts:42`). **Not `baseInstructions`** either, which replaces Codex's own system prompt.

### 6. History and ids

- **crowd's event store stays the history**, as for Claude. Codex's rollout under `CODEX_HOME` is the conversation's record, the role Claude Code's JSONL transcript plays. A resume reads it, and the store never writes it. The runner resumes with `excludeTurns: true`, as T3 does, and doesn't rebuild items from Codex's turns. Codex's resumed history isn't complete anyway: the probe's declined command was missing from it.
- **The Codex thread id is the session's `conversation_id`** in `session.started`.
- **Ids are derived from Codex's own ids**, which come back unchanged after a resume in a fresh process:
  - `turn:codex:<turn id>`
  - `item:codex:<thread id>:<item id>`
  - `request:codex:<thread id>:<item id>`, plus `#<approval id>` when Codex sends one

  Codex's item ids are UUIDv7 for user messages, the model's call id for tool calls, and the response item id for assistant messages. The last two come from the model and aren't guaranteed unique across threads, so the thread id is part of the id. The contract ticket ([#1868](https://github.com/corveil/crow/issues/1868)) added the `codex` harness without these forms. [#1870](https://github.com/corveil/crow/issues/1870), which derives them, adds them to `AgentRuntimeID`. Readers still treat ids as opaque.

**Amended by T8 ([#1874](https://github.com/corveil/crow/issues/1874), 2026-12-22): a first resume onto an empty store imports.** A session switched from the terminal resumes a thread crowd's store has nothing of, and the SDK view would open blank. So, as Claude's runner does from its transcript ([#1686](https://github.com/corveil/crow/issues/1686)), a runner started with `import_history` reads the thread's turns back from Codex and emits them before anything live. The store is still the history: crowd asks only while it holds no item of the session, never on a reconnect.

- **From `thread/turns/list`**, newest first with `itemsView: "full"`, paged until the pages hold more than the cap. A probe on 0.171.0 found the turns of a thread `codex exec` wrote came back whole: the user message, reasoning, the command with its output and exit code, the reply, each item's times, and the turn's status and duration. Not `thread/read` with `includeTurns`, which 0.171.0 deprecates for paginated threads with a `deprecationNotice`, and not the rollout file, whose format is Codex's to change. The read takes no writer lock.
- **Through the same translator** as live notifications, so an imported row has the id and shape the live one had, already finished (`imported: true` on both turn events). The events go out before what the load sent (`session.started`), since they are older and a stream's `at` never goes back. The caps are Claude's: the newest turns that fit in 1,500 events and 16 MiB, with a `history_partial` notice when older ones are left out, and a `history_summary` notice for a turn Codex keeps as a summary only.
- **The read keeps its own time limit,** 4 s in all, inside crowd's 30 s wait for the start. Its pages are sent with no request deadline. The client retires, and so kills, a process whose request outlives its deadline, because an unanswered request's outcome is unknown. A read changes nothing, so a page that comes too late is dropped, and Codex lives on to run the session. A first page that doesn't come in time leaves a `history_unavailable` notice; a later one leaves the newer turns and a `history_partial` notice. A page over the client's 128 MiB message cap ends the read the same way: the pages are sent with `dropOversized`, so while only they are pending, the client skips that line and fails them instead of retiring Codex. One that late and that large, answered while another request is pending (a `turn/start`), still retires it, since the line could be that request's answer.
- **The start answers after the import,** so Codex exiting, or the runner stopping, before the import is done fails the start, as a failed load does. What was read is dropped. A switch then rolls back to the terminal, nothing follows the session's end, and the next start, onto a store that is still empty, reads the turns again.
- **Still missing:** a command auto-review declined (above), a subagent's own items, which are in its own thread, and each turn's token usage, which Codex's history doesn't keep.
- **What `thread/resume` refuses** is handled as T3 Code handles it (`CodexAdapter.ts` at 92faad2271): an archived thread is unarchived (`thread/unarchive`) and resumed again, and a thread Codex is still closing is resumed again once `thread/closed` arrives (10 s at most). A thread another process writes to (`already has an active writer`) or recorded under another provider fails the start with Codex's words and what to do. Never a new thread in its place. Archiving moves a thread's rollout out of `sessions` into a flat `archived_sessions` folder (0.171.0, probed), so `set-runtime` reads it from there. To the SDK it lets the runner unarchive the thread. To the terminal it refuses with `codex unarchive <id>`, since the terminal's restart reads only `sessions` and would start a new thread.
- **Every kind that switches for Claude Code switches for Codex:** work sessions, reviews and Managers, never a job. Both runtimes of a session read one gateway (`codexCandidateGateway`): a work session's or a review's workspace's, a Manager's by the Manager rule (CROW-1478), so a thread one of them recorded is under the provider the other runs. A Manager's thread is checked against its own folder, where its runner starts once its agent pane has closed and where its terminal opens. A Manager whose terminal Codex can't take its thread back still gets that terminal, since no verb would open one later, and is told the terminal doesn't continue the conversation; a work session or a review gets none. The Manager's notice follows its own launch (`resumableThreadID`, CROW-1409), which resumes by id whenever the rollout records the provider it runs under, whatever folder recorded it: a thread refused only for its folder or source is resumed there, and isn't reported as lost.

### 7. Client

A small JSON-RPC client in plain JS inside the runner. It is built: `Packages/CrowDaemon/agent-runtime/codex-app-server.mjs` ([#1869](https://github.com/corveil/crow/issues/1869), PR #1883), and the points below describe it.

- **The wire.** One JSON message per line over the app-server's stdio. Codex leaves out the `jsonrpc` field, and its server requests number their ids from 0.
- **`initialize`.** Sent with `capabilities.experimentalApi: true`, and `clientInfo.name` set to Crow's name, which Codex sends as `originator` and in its User-Agent.
- **Validation.** Its tests validate every fixture frame against Codex's JSON schema, vendored at the floor's tag (decision 2). The schema has to be made with `--experimental` once the runner sends `additionalContext` (#1870). Replay transcripts, as T3 keeps, test it without a model. They are hand-written from the schema until [#1884](https://github.com/corveil/crow/issues/1884) records them from a real Codex.
- **Not T3's `effect-codex-app-server`.** It is built on the Effect runtime and generated Effect schemas, and the runner is plain JS with no framework. Anything copied from T3 Code keeps its MIT notice.

### 8. Sign-in

- **The operator's own `codex`.** Crow drives the operator's `codex`, resolved as it is for terminal sessions, with its own login under its own `CODEX_HOME`.
- **Status from `account/read`.** Signing in is `codex login` in a terminal (T9, [#1875](https://github.com/corveil/crow/issues/1875); see the amendment below).
- **No credential files.** Crow never reads `~/.codex/auth.json`. On this runtime it doesn't need it for the gateway's upstream either (decision 3).
- **No managed Codex.** Crow doesn't download or manage a Codex, as T3 does.

*Amended 2026-12-22 (crow#1875):* T9 shipped the status half only. crowd's host check runs the bundle's `node agent-runner.mjs --codex-account <codex>`, which starts a `codex app-server` of its own and asks `account/read` (with `refreshToken: false`) and, for a ChatGPT sign-in, `account/rateLimits/read`. `crow agents runtime-status` and Settings show the state, the method and the plan, never the email. Signed out is a warning that says to run `codex login`. Crow doesn't call `account/login/start`, from the SDK view or anywhere else: a sign-in Crow drives would have to be built against the real service, and `codex login` already works. Codex's 5-hour and weekly windows come from that read and then from every Codex SDK session's `account/rateLimits/updated`, which crowd keeps per window, newest first, for the one account a host has. Signed out or on an API key, the windows seen before are dropped.

### 8a. Reviews, Managers and jobs (crow#1875)

- **A review keeps the clone's config out.** A review clone is the PR head, and Codex loads a project's `.codex/` (config, hooks, exec policies) only when the folder is a trusted project. The review's runner sets that per thread: its `config` marks the clone, by its path and its real path, `trust_level = "untrusted"`, and sets `project_doc_max_bytes = 0`, so the PR's `AGENTS.md` isn't read either. That outranks a `[projects]` entry in the user's `config.toml`. On every load the runner then asks `config/read` with `includeLayers`, and refuses the review if any project layer is enabled. The launch gate still strips the clone's `.codex/` and seeds no trust, as for a terminal review (CROW-1406), and Crow writes no hooks into the clone. crowd sends the start option `review_isolation`, refuses a Codex review without it, and refuses a runner whose `start` reply doesn't report it applied it, as it does Claude Code's `setting_sources` (#1635). Probed on 0.171.0: with the override, a trusted clone's `model` and `developer_instructions` and its `AGENTS.md` never reached the mock model, and neither its `.codex/hooks.json` hooks (which also need a trusted hash) nor its `.claude/settings.json` hooks ran. The user's own `$CODEX_HOME/AGENTS.md` still did.
- **A review strips the clone's skills.** Codex lists a project's skills even in an untrusted folder, which the thread's `config` can't change. Probed on 0.171.0 with `skills/list` on an untrusted clone: `.agents/skills/` and `.codex/skills/` are listed (`.claude/skills/`, a root `skills/` and a nested `sub/.agents/` are not), and with `.agents/` and `.codex/` stripped none is. So a Codex review strips `.agents/` with `.codex/` (crow#1875 review), at creation and on every launch, as Muse and Antigravity reviews do, and `crow review restrip` removes both after `gh pr checkout`. 0.171.0 has no switch that turns project skills off for one thread (`skip_host_skill_discovery` is under development). One window remains: Codex watches skill files (`skills/changed`), so a PR's skills could be offered between the brief's `gh pr checkout` and the re-strip right after it.
- **A review uses the auto-reviewer.** A review starts in `auto` when review auto-permission is on (`default` otherwise), and Codex's `auto` row is on-request approvals with `approvalsReviewer: auto_review` (decision 4), the reviewer CROW-1406 turns on for a terminal review.
- **A review never gets Claude's gateway.** `codex app-server` passes its environment to every command it runs, so a Codex review runner carries none of the `ANTHROPIC_*` variables a Claude Code review gets. Its gateway is Codex's own (decision 3).
- **An extra Manager's development root is a writable root.** An extra Manager runs in its identity folder (ADR 0028). Claude Code gets the development root as `additional_directories`. A Codex runner gets it as `writable_roots`, added to every workspace-write turn's sandbox after the user's own.
- **A job runs on the job agent**, in the jobs mode (`auto` or `default`). Never `dontAsk`, and never approvals off with full access.
- **The host check gates the default.** A Codex Manager, job or review takes the SDK, by default or asked for, only when the host check says Codex starts here, as a Codex work session does (crow#1872). T8 ([#1874](https://github.com/corveil/crow/issues/1874)) moves a Codex Manager or review between runtimes, but only when asked, and a job not at all. So "not checked yet" isn't read as "can't start": right after `crowd` starts, before its first host check has answered, a default that puts Codex on the SDK waits for that check (20 s at most; `SessionService.sdkHost(forDefault:agent:)`). That covers the primary Manager created on the first board-poll tick. Claude Code, a terminal default and an existing primary never wait. A default the check holds back is logged with its reason.

### The Codex capability set

`AgentRuntimeCapabilities.codex` (`Packages/CrowCore/Sources/CrowCore/AgentRuntime/AgentRuntimeCapabilities.swift`, #1868) defers to this ADR to confirm its flags. On 0.179.0:

| Flag | Value | Evidence |
|---|---|---|
| Interrupt | on | Probed: `turn/interrupt` ended the turn as `interrupted`. |
| Active steering | on | Probed: `turn/steer` was accepted mid-turn. |
| Queued messages | on | The runner holds the queue: Codex has none. Nothing to probe in Codex. |
| Streamed text and reasoning | on | Probed: `item/agentMessage/delta`, `item/reasoning/summaryTextDelta`. |
| Tool item ids, started, completed, output | on | Probed: a command's `item/completed` carried its call id and output. `item/started` is in the schema. |
| Command approval | on | Probed in `plan` and `default` (`item/commandExecution/requestApproval`). |
| File-change approval | on | Probed: `item/fileChange/requestApproval` for a write outside the writable roots. |
| File-read approval | off | Codex reads inside its sandbox without asking. No request kind exists for a read. |
| Approvals live only | on | A server request waits on its answer, and `serverRequest/resolved` withdraws it. |
| Todo list | on | Schema only: `turn/plan/updated`. Not probed. |
| Structured questions | on | Schema only: `item/tool/requestUserInput`. Not probed. |
| Proposed plan | off | [#1639](https://github.com/corveil/crow/issues/1639). |
| Subagents and their lifecycle | on | Schema only: the `multi_agent_v1` tool and `parentThreadId`. Not probed. |
| Images as content | on | Schema only: `UserInput` has `image` and `localImage`. Not probed. |
| Checkpointing | off | Not built (crow#1637). |
| Components | off | No `show_component` for Codex yet (decision 3). |

Nothing probed contradicts a flag. The four that rest on the schema alone are checked by #1870 and #1871 when they build them. As the capability set's own comment says, a flag the producer can't honour is turned off there and in the runner's copy together.

## Consequences

- **Easier.** Codex sessions get what Claude's SDK sessions have: approvals and questions as requests, interrupts, typed items and a status that comes from the protocol, all in the same contract and view. Many of the Codex gaps ADR 0015 records don't exist on this path: hooks that don't load in linked worktrees ([#1669](https://github.com/corveil/crow/issues/1669)), TUI startup prompts, and remote control by paste. No `-c` means removing it upstream changes nothing here.
- **Experimental API.** `additionalContext` and `experimentalApi` can change without a deprecation cycle. Moving the floor makes the schema again and reruns the replay fixtures, which catches a change in the versions Crow accepts. A Codex newer than the floor can still break it, and the runner reports the refused request as a notice. The fallback, at a cost, is `developerInstructions` at load time.
- **The gateway key needs care.** Because the app-server's environment carries the key, the exclude list must name every secret Crow puts there. A test pins that list beside the environment it guards.
- **Gateway changes can block a resume.** Turning the gateway on or off changes which threads can resume, as ADR 0030 found for the terminal. Here it is a hard error, not a silent skip, and the runner reports it.
- **One Codex process per SDK session**, and a floor of 0.171.0 that an older install must update past.
- **Two records of a conversation**, Codex's rollout and crowd's store, under the same rule as Claude: one runtime owns the thread at a time, and Codex's writer lock enforces it.
- **Sandbox settings carry over, and loads are narrower.** The user's `[sandbox_workspace_write]` applies on this runtime, as in a terminal session. A load runs read-only until the first turn sets the mode's policy.
- **Unchanged.** Terminal Codex sessions keep their `-c` launch (ADR 0030, CROW-1406) and stay frozen under ADR 0015. A session leaves that path only by switching to the SDK runtime (T8, [#1874](https://github.com/corveil/crow/issues/1874)), and comes back to it on the same thread, by `codex resume <id>`.
- **The terminal path leaks the key too.** The probe's finding applies to a routed terminal session, whose commands inherit the key Crow exports into the pane. `CodexGatewayArgs.swift` still says Codex's default policy excludes it. That is [#1888](https://github.com/corveil/crow/issues/1888), filed apart from this epic as a credential exposure rather than a capability gap (ADR 0015).

## Alternatives considered

- **One shared app-server, as T3 runs it.** Not chosen. It needs its own supervisor and a frame router, it has one environment for every session, and one crash ends every session (decision 1).
- **`codex app-server daemon` or `proxy`.** Not chosen. It is one process per machine on a fixed control socket, the matrix's objection.
- **`codex exec --json` per turn.** Not chosen. It has no approvals mid-turn, no steering and no interrupt, and it starts a process per turn.
- **ACP through a Codex adapter.** Not chosen. Codex's own protocol carries the reviewer, the sandbox and `additionalContext`, which ACP has no words for. ACP stays the route for harnesses without a protocol of their own ([#1636](https://github.com/corveil/crow/issues/1636)).
- **`-c` for per-session settings.** Not chosen. The key list is frozen from 0.175.0, and the thread's `config` does the same per thread.
- **`developerInstructions` for the brief.** Not chosen. It is fixed at load, and a collaboration mode overrides it.
- **A 0.166.0 floor, as the ticket suggested.** Not chosen. It would need the brief injected again after every compaction on 0.166–0.170.
- **T3's Effect-based client package.** Not chosen. The runner is plain JS.
- **A Codex that Crow downloads and manages.** Not chosen. Crow drives the operator's own install, as it does for Claude.

## References

- PR: [crow#1887](https://github.com/corveil/crow/pull/1887) (this ADR).
- Epic: [crow#1866](https://github.com/corveil/crow/issues/1866). This ADR: [crow#1867](https://github.com/corveil/crow/issues/1867). Contract: [#1868](https://github.com/corveil/crow/issues/1868). Client: [#1869](https://github.com/corveil/crow/issues/1869). Runner: [#1870](https://github.com/corveil/crow/issues/1870), [#1871](https://github.com/corveil/crow/issues/1871). crowd: [#1872](https://github.com/corveil/crow/issues/1872). View: [#1873](https://github.com/corveil/crow/issues/1873). Flip: [#1874](https://github.com/corveil/crow/issues/1874). Managers, jobs, reviews and sign-in: [#1875](https://github.com/corveil/crow/issues/1875). Recorded transcripts: [#1884](https://github.com/corveil/crow/issues/1884). The terminal key leak: [#1888](https://github.com/corveil/crow/issues/1888). Earlier: [#1636](https://github.com/corveil/crow/issues/1636), [#1674](https://github.com/corveil/crow/issues/1674), [#1669](https://github.com/corveil/crow/issues/1669). Built so far: the contract (PR #1882) and the client (PR #1883).
- Related ADRs: [0001](./0001-tmux-only-terminal-backend.md), [0014](./0014-pluggable-coding-agent-adapter.md), [0015](./0015-harness-capability-tiers.md), [0030](./0030-codex-through-the-workspace-gateway.md), [0033](./0033-agent-sdk-chat-typescript-sidecar.md), [0035](./0035-sdk-runtime-for-claude-sessions.md).
- Code: [`Packages/CrowDaemon/agent-runtime/`](../../Packages/CrowDaemon/agent-runtime/) (`codex-app-server.mjs` and `vendor/codex-app-server-protocol/`), [`Packages/CrowCore/Sources/CrowCore/AgentRuntime/AgentRuntimeCapabilities.swift`](../../Packages/CrowCore/Sources/CrowCore/AgentRuntime/AgentRuntimeCapabilities.swift), [`Packages/CrowEngine/Sources/CrowEngine/AgentRuntimeControl.swift`](../../Packages/CrowEngine/Sources/CrowEngine/AgentRuntimeControl.swift), [`Packages/CrowCodex/Sources/CrowCodex/`](../../Packages/CrowCodex/Sources/CrowCodex/) (the terminal path: `CodexGatewayArgs`, `OpenAICodexAgent.autoReviewConfigOverrides`, `CodexVersionProbe`).
- T3 Code at `92faad2271`: `apps/server/src/orchestration-v2/Adapters/CodexAdapter.ts`, `apps/server/src/provider/CodexDeveloperInstructions.ts`, `apps/server/src/provider/model-manifest.json`, `apps/server/src/provider/CodexInstallation.ts`, `apps/server/src/provider/codexLaunchArgs.ts`, `packages/effect-codex-app-server/`.
- Codex: [`codex-rs/utils/cli/src/legacy_fields.rs` at `rust-v0.179.0`](https://github.com/openai/codex/blob/rust-v0.179.0/codex-rs/utils/cli/src/legacy_fields.rs), [openai/codex#65357](https://github.com/openai/codex/pull/65357), [openai/codex#65236](https://github.com/openai/codex/pull/65236).
