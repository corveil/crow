# Agent SDK runtime sidecar

crow#1615, part of the SDK runtime epic (crow#1612). First built as the crow#1524 spike ([ADR 0033](../../../docs/adr/0033-agent-sdk-chat-typescript-sidecar.md)).

`crowd` starts one `node agent-runtime.mjs` per Crow session that runs on the Claude Agent SDK, and talks to it over stdio. stdout starts with one `hello` line, `{"type":"hello","protocol":1,"sdk_version":"…","node_version":"v…"}`; `crowd` reads it before it sends any command, and refuses and kills a sidecar whose `protocol` differs from the bundle's `versions.json`. After that, stdout carries one JSON event per line and stdin one JSON command per line, in one of two protocols that `--protocol` picks.

### `--protocol canonical`: the runtime event contract

crow#1617. Every event is an envelope of [ADR 0035](../../../docs/adr/0035-sdk-runtime-for-claude-sessions.md)'s contract, `{v, session_id, runner_seq, at, type, payload}`, and validates against its schema (`Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/schema.json`). It needs `--session-id <the Crow session UUID>`; it never takes the id from `CROW_SESSION_ID`, which can belong to whatever terminal started `crowd`. `runtime-events.mjs` turns SDK messages into these events. `createCanonicalBridge` in `bridge.mjs` runs the query, the requests and the commands.

- **Session.** `system/init` is `session.started`, with the conversation id, model, permission mode, versions and Claude's capabilities. It comes again when the conversation changes, for example after `/clear`. `session.ended` comes when the sidecar stops.
- **Turns.** A `message` command's `command_id` names its user item and its turn, so ids are derived and the same SDK messages always produce the same ids. A turn ends with `turn.completed`: its status, its usage summed over every result in the turn (the main conversation's calls, as Claude Code's `result.usage` counts them), its cost and duration, and a `failure` with a class when it failed (`usage_limit`, `provider_error`, `transport_error`, `permission_error`, `validation_error`, `unknown`). The cost is the turn's share of Claude Code's running total for the query. A resumed query (`--resume`, or the bridge's restart after a failure) starts from the total its transcript saved, which no frame states, so the first turn after a resume carries no `cost_usd` rather than the whole conversation's.
- **Items.** Claude's text and thinking stream as `item.delta`, at most one per item every 50 ms, and end in one `item.upserted` with the full text. Tool calls carry their full input and output, cut only past 1 MiB of input and 256 KiB of output text, and flagged when cut. TodoWrite, TaskCreate and TaskUpdate keep one `todo_list` item up to date. A subagent's work sits under its task item (`parent_item_id`). Frames that arrive before the subagent's task starts wait for it, up to 64 subagents of 256 frames each. A background subagent (Claude Code's default, read from the launch result) keeps its thread open past the turn that launched it, until its `task_notification` or the query's end; then the sidecar finishes and forgets the thread, as a turn's close does for its own items, so a long session holds nothing per finished subagent.
- **Requests.** Approvals and questions are `request.opened`, answered by `respond`, and always end in exactly one `request.resolved`: answered, withdrawn by Claude Code (the SDK aborts it), or settled when the query ends. A turn ending doesn't settle them: Claude Code withdraws its own prompts, and a background subagent's request stays answerable after the turn that launched it. ExitPlanMode is an ordinary approval; accepting it applies the mode change Claude proposed.
- **Usage.** `usage.updated` carries the context window's use as the turn runs, plan rate limits from `rate_limit_event`, and the answer to `get_usage`.
- **Notices** report compaction, API retries, hooks, interrupts that get no answer, refused commands, and anything else worth showing that is not part of a turn. The hook notices come from SDK callback hooks (Stop, SubagentStart, SubagentStop, Notification, PreCompact), which run even with the settings files' hooks off: `disableAllHooks` covers settings and plugin hooks only, and the live test checks it.
- **Watchdogs.** An `interrupt` is followed by `close()` after 10 s, then by an `interrupt_unresponsive` notice after 10 s more. A model request with no answer for 10 minutes fails its turn as `transport_error` (`stalled`); a long tool call does not count. The stalled query is then stopped like an interrupted one: interrupt, `close()` after 10 s without an answer, then `interrupt_unresponsive` 10 s later. Until Claude Code reports that turn's own result, its late frames, approvals and result open and close no other turn, and a message sent meanwhile waits behind it. A stream that ends with a turn still open fails it as `transport_error`.

Commands:

- `{"op":"message","command_id":"<uuid>","content":"…"|[blocks],"mode"?:"start"|"steer"|"queue"}`. `content` is a string, or text and image blocks (PNG, JPEG, GIF, WebP, base64, at most 5 MB of base64 each). `steer` adds the message to the running turn (`priority: "next"`); `queue` runs it as the next turn (`priority: "later"`). A `start` while a turn runs is queued, and so is one sent while Claude Code still holds a queued message (a steer an interrupt kept, or a queued message whose turn hasn't begun): those run first. A queued message gets its turn when Claude Code names it (the echo fields on the turn's first stream event, or `command_lifecycle`); a turn Claude starts by itself, such as a background task's wake, names none and leaves queued messages waiting. Only with a CLI that never names them is the oldest queued message taken as the next turn. A `command_id` already seen is ignored, so a resend is safe. A steer stays `pending` until Claude takes it in. If its turn ends first, it stays in Claude Code's queue and runs as the next turn, so it becomes a queued message. After a failed turn the sidecar asks Claude Code to drop it (`cancel_async_message`, feature-detected), and marks it `cancelled` only when Claude Code confirms. A turn whose result is in but which waits on a steer closes, as completed, once no untaken steer is left: when Claude Code drops it, or when an interrupt's receipt (`still_queued`) leaves it queued to run on its own.
- `{"op":"respond","request_id":…,"decision":"accept"|"accept_for_session"|"decline"|"cancel","feedback"?:"…","answers"?:{"q1":["label"]}}`. `accept_for_session` (or `acceptForSession`) also keeps, for the rest of the session, exactly the rules Claude Code suggested for the ask. A request whose ask carries no suggestions, or where Claude Code asked not to offer it, doesn't offer it (`offered_decisions`), and `respond` refuses it: the sidecar never makes up a rule for the whole tool. `decline` passes the feedback to Claude. `cancel` stops the turn as well. A question is answered with `accept` and an answer for every question.
- `{"op":"interrupt"}` and `{"op":"get_usage"}`. `get_usage` reports plan limits when this SDK can read them, and `rate_limits_available: false` when it can't. Sent before any `message`, it starts Claude Code for that call, which sends nothing to the model.

Flags: `--permission-mode default|acceptEdits|bypassPermissions|plan|dontAsk|auto`, `--effort low|medium|high|xhigh|max`, `--model`, `--resume <conversation id>`, `--thinking-display summarized|omitted`, and `--settings-hooks` to keep the settings files' hooks on. A value outside those lists exits 2 at spawn, under either protocol.

### `--protocol legacy`: the chat spike's events

The default, until crow#1632 removes the spike.

- **stdout:** the kinds Web Chat already renders (`user`, `assistant`, `tool_call`, `tool_result`, `turn_end`, `notice`), and the SDK's own (`ready`, `delta`, `permission`, `question`, `resolved`, `error`, `exit`, `command_error`).
- **stdin:**
  - `{"op":"message","text":…}`
  - `{"op":"respond","request_id":…,"behavior":"allow"|"deny","message"?,"answers"?}`
  - `{"op":"interrupt"}`

### Both

`bridge.mjs` holds the logic: the `query()` options, the two bridges, and `canUseTool` to requests and back. `PROTOCOL_VERSION` lives there too; it is the runtime event contract's version (`AgentRuntimeProtocol.version`, [ADR 0035](../../../docs/adr/0035-sdk-runtime-for-claude-sessions.md)), and a Swift test fails if the two differ. `sidecar.mjs` is the stdio entry point.

The options match the terminal agent (the `claude_code` prompt; user, project and local settings) with one exception: **hooks are off** (`settings: {disableAllHooks: true}`). Crow's hooks live in the worktree's `settings.local.json` and name the Crow session, so an SDK turn would otherwise repoint the session's recorded conversation at the SDK one. Request ids are unique per sidecar.

## The detached runner (crow#1618)

A session on the SDK runtime runs its agent in `runner.mjs` (bundled as `agent-runner.mjs`), not in the stdio sidecar. `crowd`'s `AgentRuntimeSupervisor` starts one per session and talks to it over a Unix socket. The runner is detached: it outlives `crowd`, so a `crowd` restart or upgrade only closes the connection, and the next `crowd` reconnects.

- **Launch.** `node agent-runner.mjs --session <uuid> --socket <path> --record <path>`, started with `posix_spawn` in its own session (`setsid`; on macOS every descriptor not named is closed, on Linux `crowd` closes its own). Stdin is `/dev/null`; stdout and stderr go to the runner log. It is never a tmux window. Under systemd (`INVOCATION_ID` set) it starts in its own user scope (`systemd-run --user --scope`) so stopping `crowd`'s unit leaves it running; when a user scope can't be made, the runner stays in `crowd`'s cgroup and `KillMode=process` (or `CROW_AGENT_RUNNER_SYSTEMD=0` to skip the probe) is the fallback. `crowd` reaps the runners it starts. A runner started before `crowd` re-exec'd itself is still its child; its exit is collected when `crowd` next checks the pid, so it never lingers as a zombie that looks alive.
- **Files** in `~/.local/share/crow/rt/` (0700): `<uuid>.sock` (0600), `<uuid>.json` (the record `crowd` creates with O_EXCL: pid, process start time, a random `runner_id`, protocol and versions), `<uuid>.journal`, `<uuid>.log` (5 MiB, rotated once), and `bundles/<version>/`, the copy of the bundle each runner runs from, so replacing `crowd`'s own bundle never changes a live runner's script. A socket path longer than `sun_path` allows (104 bytes on macOS, 108 on Linux) is refused with the reason.
- **`claude`** runs in its own process group under a `/bin/sh` watcher (`claude-process.mjs`). The watcher holds a pipe only the runner holds: when the runner dies, the pipe closes and the watcher sends the group SIGTERM, then SIGKILL 5 s later. Processes `claude` leaves behind are killed when it exits.
- **Protocol** (`runner-core.mjs`, `RUNNER_PROTOCOL_VERSION`), one JSON object per line. `crowd` → runner: `hello {protocol, crowd_version, ack_through}`, `start`, `message` (a UUID `command_id`, which is also the message's SDK uuid, content blocks, mode `start` | `steer` | `queue`), `respond` (`decision` `accept` | `accept_for_session` | `decline` | `cancel`, `feedback`, question `answers`), `interrupt`, `force_stop`, `set_options`, `ack {through}`, `shutdown {reason, when: now|idle}`. Runner → `crowd`: `welcome`, `event {runner_seq, event_id, event}`, `result {command_id, ok, error?}`. Commands carry ids and are applied once. One connection at a time: a newer `hello` replaces the older connection. `hello`, `welcome` and `shutdown` never change shape, so a `crowd` and a runner of different protocols can still agree to part.
- **Events.** The runner drives the canonical bridge (`createCanonicalBridge`, above), so every `event` is the runtime event contract's envelope (ADR 0035), with the runner's `runner_seq`. Its own notices (`force_stopped`, `journal_full`, `claude_start_failed`) and `session.ended` go through the same translator. The turn is the translator's: it opens one when Claude Code runs a message, a steer it runs as the next turn included, and closes it with Claude Code's result, so `turn_state`, `interrupt` and `shutdown {when: "idle"}` follow what Claude Code is doing. With a turn running, `start` and `queue` messages wait in Claude Code's queue and `steer` joins the turn. An interrupt the turn ignores escalates as the bridge's does: the query is closed after 10 s, and Claude is reported unresponsive 10 s later.
- **Journal** (`runner-journal.mjs`). Every event is written to the journal before it is sent, and kept until `crowd` acks it; `crowd` acks only after its event sink stored the event, and on reconnect says `hello` with the last one stored. A store that fails is never acked: `crowd` reconnects and the runner resends from the last stored event. A dead runner's journal the sink can't take yet is kept, and stored before that session's next runner starts. Only the newest snapshot of a streaming item is kept. At 64 MiB unacked the turn is interrupted and a `journal_full` notice says why.
- **Conversation.** Resumed by id (`resume`), never `continue`. Hooks stay on (`settingSources: user, project, local`), so `crow hook-event` fires for an SDK session as for a terminal one. A work session starts in `plan`, or `auto` when `coderViewAutoPermissionMode` is on, and keeps its mode in `Session.agentPermissionMode`.
- **Stop.** `crowd` sends `shutdown` and waits up to 8 s from then, whether or not the runner answers, before it sends SIGTERM and then SIGKILL to the runner's group. A killed runner's `claude`, in its own group, gets its watcher's SIGTERM; `crowd` waits for it to exit and kills its group after the grace period, so when `stop` returns no process holds the transcript. The runner closes its query, gives `claude` 5 s (then SIGTERM, and SIGKILL 1 s later), sends its last events, waits up to 1 s for their acks, and removes its socket, record and journal once they are acked: at most 7 s, inside `crowd`'s window (a test keeps the two aligned). A SIGTERM during that shutdown cuts it short: `claude`'s group gets SIGKILL and unacked events stay in the journal. A journal `crowd` never acked stays with the record, and the next `crowd` stores it. **Force stop** kills `claude`'s group (SIGTERM, then SIGKILL after 3 s): the open turn ends as interrupted and its requests as cancelled, and the runner stays for the next message. A message sent before the killed query has ended (or one an escalated interrupt or a stall stop is closing) waits in the bridge, then starts a new query that resumes the conversation by id. With no `crowd` connected for 24 h and nothing running or waiting, the runner exits on its own.

## What it runs, and as whom

- **Node 18.14.0 or newer** on the host. Crow does not ship Node; `crowd` checks the version at startup (`crow agents runtime-status`).
- **The operator's own Claude Code.** `crowd` always passes `--claude` (from the Claude agent's resolved binary, so `defaults.binaries` applies). The SDK is installed with `--omit=optional`, so it has no `claude` of its own.
- **Sign-in** is whatever that `claude` already uses: an SDK session runs under the same login as a terminal session (see ADR 0035).
- **Environment.** `crowd` builds the child's environment with `AgentRuntimeEnvironment` (CrowEngine). It starts from `claudeProcessEnvironment(account:)` (crow#1616): the login-shell environment without a parent Claude Code session's variables, `CLAUDE_CODE_ENTRYPOINT=crow` unless Claude's settings set it, and `CLAUDE_CONFIG_DIR` for a workspace's own Claude account (never `HOME`). Then `CROW_SESSION_ID` and `CROW_ARTIFACTS_DIR`, the OTEL variables when Crow's receiver is up, and the workspace gateway rule that the terminal launch applies. Gateway header values never enter the environment; Claude Code reads them from the worktree's `.claude/settings.local.json`. The sidecar strips the same parent-session list again (`INHERITED_SESSION_VARS`; a Swift test keeps the two equal).

## Probe mode

`node agent-runtime.mjs --probe --claude <path>` (crow#1616) tells `crowd` which Claude account an environment signs in as, for `crow agents auth-status` and Settings → Integrations. It writes `hello`, then one line, and exits:

```json
{"type":"probe","ok":true,"account":{"email":…,"organization":…,"subscription_type":…,"token_source":…,"api_key_source":…,"api_provider":…},"usage":{"rate_limits_available":true,"rate_limits":{…}}|null}
```

It runs one isolated `query()`: `persistSession: false`, user / project / local settings with `disableAllHooks`, no tools (`allowedTools: []`), no MCP servers (`mcpServers: {}`, and `strictMcpConfig` unless a managed MCP config exists, which forbids it), the child's stderr ignored, and `ENABLE_CLAUDEAI_MCP_SERVERS=false`, `CLAUDE_CODE_AUTO_CONNECT_IDE=0`, `CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL=1` and `MISE_OFFLINE=1` in its environment. The prompt never yields, so no message is sent and no model request is made. It reads `initializationResult().account`, then, only if the query has the SDK's experimental usage method, its plan rate limits (`skipBehaviors: true`, 4 s limit). The whole probe stops after 25 s (`{"ok":false,"error":…}`).

## Build

`scripts/build-agent-runtime.sh` (run by `make daemon` and `scripts/package-release.sh`):

1. runs `npm ci --no-audit --no-fund --omit=optional` here;
2. bundles `sidecar.mjs` and `runner.mjs` with esbuild, each into one ESM file: `agent-runtime.mjs` and `agent-runner.mjs` in `Packages/CrowDaemon/Sources/CrowDaemon/Resources/agent-runtime/`;
3. writes `versions.json` beside them (`protocol`, `runner_protocol`, `sdk_version`, `claude_code_version`, `node_min`);
4. copies the licence file of every third-party package in the bundle into `THIRD_PARTY_LICENSES/`;
5. fails if any output file is Mach-O;
6. runs the built `agent-runtime.mjs` as `crowd` starts it (and `agent-runner.mjs --check`), and fails unless each says `hello` first, with this build's protocol and SDK version, and exits 0. esbuild can defer a failure to run time (a bundled package's `require()` of a non-built-in module), so this is what proves the shipped file starts. CI also builds and runs it on Node 18.14, the floor.

The generated files are gitignored. Without `npm`, or when `npm ci` fails (offline), `make daemon` warns once and still builds `crowd`, which keeps the bundle it had or reports "bundle missing". A node older than 18.14 skips step 6 with a warning. A release build (`--require`) fails in all three cases instead.

In development, `CROW_AGENT_RUNTIME_DIR` points `crowd` at another folder holding `agent-runtime.mjs` and `versions.json`, like `CROW_WEB_DIR` for the web UI.

## Run it (the chat spike)

The crow#1524 chat spike still drives this sidecar until crow#1632 removes it. Start a `crowd` from this branch *instead of* your usual one (quit Crow first; two crowds share the store, the tmux cockpit and the dev root's scaffolding):

```bash
make daemon                                         # builds the bundle too
CROW_AGENT_SDK_SPIKE=bundled .build/debug/crowd     # the shipped bundle
CROW_AGENT_SDK_SPIKE="$PWD/Packages/CrowDaemon/agent-runtime" .build/debug/crowd   # from source (npm ci here first)
```

Then turn on Chat view (`crow ui set --chat-view true`), open a Claude work session, switch it to **Chat** once (that is when the browser asks `crowd` whether the spike is on), and pick **SDK** in the header's **Terminal | Chat | SDK** toggle.

## Tests

- `npm ci --no-audit --no-fund --omit=optional && npm test` here runs every `*.test.mjs`, against a fake `query()` and a fake clock. No network. CI runs it on Node 22 and on Node 18.14.
  - `bridge.test.mjs`: the legacy bridge (streaming, approval, question, deny, interrupt and errors), probe mode's isolated options, environment, usage and deadline, and the real `sidecar.mjs` for its `hello` line.
  - `runtime-events.test.mjs`: the golden tests. Each `fixtures/sdk/<scenario>.ndjson` (SDK messages, commands and clock steps) plays through the canonical bridge, and the events, without their timestamps, must equal the contract's golden `<scenario>.json` (read in place from `Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/`). Every event must also validate against `schema.json`. It also covers the translator: coalescing, caps, todo lists, subagent buffering, usage and failure classes.
  - `canonical-bridge.test.mjs`: commands, approvals and questions, steering and queueing, interrupt escalation, the stall watchdog, `get_usage`, hooks, the query options, and the real `sidecar.mjs --protocol canonical`.
  - `live.test.mjs`: replays `fixtures/sdk/live-turn.ndjson`, one recorded live turn, and checks what it must show.
  - `runner.test.mjs`: the detached runner over the real canonical bridge and a scripted query: the journal, acks and resends, commands and their ids, turns and steers, `shutdown {when: "idle"}` and its time budget, force stop and held messages, the orphan exit, every event it sends against `schema.json`, the `claude` watcher against real processes, and a real `runner.mjs` over its socket.
- `CROW_LIVE_AGENT_SDK=1 npm test` also runs that turn for real: it edits a temp file, runs a Bash command, keeps a todo list and starts a subagent, then checks the events. It calls the model, about a dollar on Opus. `live.test.mjs` lists its variables, including how to record a new `live-turn.ndjson`.
- `swift test --package-path Packages/CrowDaemon --filter AgentRuntimeSupervisor` runs `crowd`'s half of the runner against a fake world (pids, signals, runners by socket path; records and journals on a temp dir). `CROW_LIVE_AGENT_SDK=1` adds one real runner: a turn, then a `crowd` restart while `claude` writes a second answer, which the same runner finishes, and a clean stop; every event stored must decode as `AgentRuntimeEvent`. `CROW_LIVE_CWD` is the folder the session runs in (default: a temp folder); `claude` signs in as it would there.
- `bash scripts/build-agent-runtime_test.sh` tests the build script's licence and Mach-O checks.
- `swift test --package-path Packages/CrowDaemon --filter AgentRuntimeBundle` tests how `crowd` finds the bundle and checks the handshake.
- `swift test --package-path Packages/CrowDaemon --filter AgentSDKSpike` runs `crowd`'s half of the spike (a fake launcher, plus `/bin/sh` standing in for node).
- `CROW_LIVE_AGENT_SDK=1 swift test --package-path Packages/CrowDaemon --filter AgentSDKSpike` also runs one real turn through this sidecar. It calls the model and costs a few cents.
- `node Packages/CrowDaemon/web-tests/chat-sdk.test.js` runs the web UI's SDK mode in jsdom.
