# 0035 — Claude sessions can run on Crow's SDK runtime instead of a tmux pane

- **Status:** Accepted
- **Date:** 2026-12-08
- **Deciders:** Crow maintainers

## Context

Every Crow agent runs in a tmux pane ([ADR 0001](./0001-tmux-only-terminal-backend.md)). Crow learns what the agent is doing from Claude Code's hooks and from the transcript file it writes, and the Chat view ([`docs/web-chat-view.md`](../web-chat-view.md)) is a second view of that file. So approvals never reach Chat, questions are answered by typing keys into a picker, nothing streams, and the session's status is only as good as the last hook.

[ADR 0033](./0033-agent-sdk-chat-typescript-sidecar.md) looked at driving Claude through the Agent SDK in a sidecar, and its spike ran a turn end to end. It stayed Proposed. The spike keeps its events in memory, shapes them for its own renderer, and runs next to a terminal agent that shares the session.

The operator has now chosen how the real feature works (the SDK runtime epic, crow#1612). This ADR records those choices. It also records the event contract every part of the epic shares. The spike's events (`spikes/agent-sdk-sidecar/bridge.mjs`) can't be that contract: they have no ids of their own, no turn ids and no sequence numbers, they drop subagent messages, and they cut tool input to 300 characters. The event store, the runner, the sidecar mapping and the UI are built in parallel, so they need one typed, versioned shape before any of them starts.

## Decision

**A Claude work session can run on Crow's SDK runtime instead of in a tmux pane.** Crow's own sidecar drives the operator's Claude Code through the Agent SDK in a detached runner. crowd stores the runner's typed events in SQLite and folds them into projections, and a separate SDK view renders them. The terminal runtime stays the default, and nothing about it changes.

- **Protocol.** Claude runs through Crow's own Agent SDK sidecar, not ACP. The sidecar maps SDK messages onto Crow's event contract (below), so nothing past the sidecar knows an SDK message type. Other harnesses may join later through ACP or Codex's app-server, emitting the same contract. That is a follow-up issue, not this epic.
- **Process.** Each SDK session has one detached runner process. It is not a child that dies with crowd: it outlives a crowd restart or upgrade, and crowd reconnects to it over a per-session Unix socket. crowd acks events by the runner's sequence number and asks for anything it missed after a reconnect. Force stop kills the runner's process group.
- **Events.** A SQLite event store with projections is the source of truth for runtime state: items, turns, open requests and the session's status row. Commands carry ids and are applied once. The JSONL transcript stays the conversation record that log sync, handoff ([ADR 0011](./0011-agent-handoff-preserves-session-not-chat.md)) and resume read. The store never writes it.
- **Flag.** Two layers. A global opt-in turns the SDK runtime on for this Crow. Then each session has a runtime, `terminal` or `sdk`. This flag is separate from the Chat view's flag, and turning one on does nothing to the other.
- **Flip.** Switching a session's runtime keeps the same conversation. Crow stops one runtime and resumes the conversation by id in the other ([ADR 0028](./0028-manager-resume-by-id.md)), in both directions. Only one runtime owns a conversation at a time, so two Claude Code processes never write one transcript.
- **Session kinds.** Work sessions first. Jobs, Managers and reviews follow as the epic's last phase, once the work-session path is done end to end.
- **Harnesses.** Claude only in v1. The event contract is provider-neutral, and capability flags say what each harness fills in, so a second harness adds a producer, not a new contract. Codex is the second: it joins through a per-session `codex app-server` under epic crow#1866, as [ADR 0042](./0042-codex-on-the-sdk-runtime.md) decides.
- **v1 scope.** A status pill and a "doing now" line; approvals in the SDK view, with Always allow; questions answered as data; streaming text and thinking; an interrupt that escalates to Force stop; typed tool rows (diffs, command output, a Tasks panel); steering or queueing a message while the agent works; model, effort and permission pickers; subagent threads; and images sent as content blocks. Plan mode with a plan card, and checkpoints with rewind, are not in v1.
- **A separate view.** The SDK runtime gets its own view, in its own files. The Chat view, `chat.js`, `ChatViewSettings`, `ChatTranscript.swift` and the terminal sessions' Chat view do not change while this is built. The SDK view may replace Chat one day; that is a later decision.
- **Packaging.** The sidecar ships as a JS bundle in crowd's resources. It needs Node 18.14 or newer on the host, the SDK's own floor, and crowd checks for it before it offers the runtime.
- **Permissions.** An SDK session starts in the permission mode the terminal launch would use for that session kind, and the operator can change it per session.
- **Sign-in.** Crow drives the operator's own installed Claude Code, with its own login. It runs only Claude Code's own `claude auth` commands, and it never reads, stores or sends credentials. Usage access beyond that is decided after v1.
- **Completed sessions (crow#1685).** Completing a session changes its status, not its agent, as on the terminal runtime. The operator's message to a completed SDK session starts its runner on the same conversation if it was stopped, and the session stays completed. crowd stops a completed session's runner only once no turn runs, no request is open and it has been idle 10 minutes. An archived session takes no messages, and its runner stops at once.
- **Phone and done.** Every SDK UI has a phone layout. v1 is done when work sessions run in SDK mode for a week with no flip back and nothing lost.

### Exception to ADR 0001

A session whose runtime is `sdk` has no tmux pane for its agent. Its shell terminals still use tmux. tmux stays Crow's only terminal backend; the SDK runtime is not a terminal backend, it is a way to run the agent without one.

### Contract

The Swift types are in [`Packages/CrowCore/Sources/CrowCore/AgentRuntime/`](../../Packages/CrowCore/Sources/CrowCore/AgentRuntime/), Foundation only, so they build on Linux. The golden fixtures and a JSON Schema (2020-12) are in [`Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/`](../../Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/). The sidecar's Node tests validate what it emits against that schema and compare their output with the same fixtures.

Every event is an envelope (`AgentRuntimeEvent`):

| Field | Meaning |
|---|---|
| `v` | The contract version, `1` (`AgentRuntimeProtocol.version`). A reader never interprets an event whose `v` is newer than it knows; crowd's event store rejects one on the way in. |
| `session_id` | The Crow session's UUID. |
| `runner_seq` | The runner's own counter, from 1 per runner. crowd acks by it and finds gaps with it after a reconnect. |
| `seq`, `session_seq` | The store's global and dense per-session sequence, set when the event is stored. |
| `at` | When it happened: ISO-8601 in UTC with milliseconds. |
| `type`, `payload` | What happened. |

| `type` | `payload` |
|---|---|
| `session.started` | The conversation id (the SDK session id), harness, model, permission mode, cwd, harness and SDK versions, `api_key_source`, and the capability flags. Sent again if the conversation id changes. |
| `session.ended` | Why: `stopped`, `crashed` or `flipped`, and the exit code if there is one. crowd writes one (`crashed`) for a runner that died without its own, whether it saw the exit or found the runner gone when it started (crow#1695). |
| `turn.started` | The turn id and its run status. A turn the agent began on its own says why in `cause`: `task_notification` and the task it reads (crow#1695). |
| `turn.completed` | The final run status, a failure if it failed, usage, `duration_ms` and `cost_usd` if known. A turn the agent began on its own carries the `cause` its result gives, which replaces `turn.started`'s: `task_notification` (with the task only when the result bears it out) or `other` when the result names something else (crow#1695). |
| `item.upserted` | A full item snapshot. The latest snapshot for an `item_id` wins. |
| `item.delta` | Text to append to a streaming item's text or thinking, between snapshots. |
| `request.opened` | A full runtime request snapshot: an approval or questions the agent waits on. |
| `request.resolved` | The request's final snapshot: answered, expired or cancelled. |
| `usage.updated` | Context-window usage, and plan rate limits when reported. |
| `task.updated` | A whole task snapshot: a background command, Monitor, subagent or workflow the harness runs, independent of turns (crow#1695). The latest snapshot for a `task_id` wins. |
| `notice` | `info`, `warning` or `error`, with a code and one line of text. |
| `suggestion.updated` | The harness's guess at the operator's next message, made after a turn: its `text` (at most 4,096 characters) and the `turn_id` it follows. It holds until the next `turn.started` or `session.started`, and a reader never sends it unless the operator accepts it (crow#1734). |

- **Items** are user messages, assistant messages, reasoning, tool calls, task lists and components (crow#1638: rows and buttons the agent shows with Crow's `show_component` tool, one item per successful call, named `item:claude:<tool use id>#component`; a button's click is an ordinary next message). A tool call carries its tool's name and kind (`command`, `file_read`, `file_change`, `search`, `web`, `mcp`, `task`, `question`, `other`), its full input up to 1 MiB, its output text up to 256 KiB, and flags that say when either was cut. A cut input keeps its shape: only its long strings are shortened, all to the same largest prefix that fits, so a cut `Edit` still has `file_path`, `old_string` and `new_string`. Cut output text keeps its start. `AgentRuntimeLimits` holds the rule and its reference implementation. A subagent is its `task` tool call; the subagent's own items name that call as their `parent_item_id`. A user message lists its images by media type, size and SHA-256, never the bytes, and an image uploaded to the session's artifact folder by its file name there.
- **Runtime requests** carry a kind (`command`, `file_read`, `file_change`, `mcp_elicitation`, `permission`, `user_input`), a status (`pending`, `resolved`, `expired`, `cancelled`) and a response capability. `live` means the runner that asked is waiting for the answer. `message` means it is gone but the operator can answer with an ordinary message (after a restart, for example). `not_resumable` says why it can't be answered. Decisions are `accept`, `accept_for_session` (Always allow), `accept_always`, `decline` and `cancel`.
- **Turns** have a run status (`preparing`, `queued`, `starting`, `running`, `waiting`, `completed`, `interrupted`, `failed`, `cancelled`) and, when they fail, a failure class (`usage_limit`, `provider_error`, `transport_error`, `permission_error`, `validation_error`, `unknown`). `interrupted` is only ever the operator's doing; a turn cut off by a runner crash is `failed` with `transport_error`. Usage counts `total_input_tokens` (uncached, cache reads and cache writes together), a different name from the provider's uncached `input_tokens` so one isn't passed off as the other. There is no rolled-back status until checkpoints exist.
- **Ids are derived, never random**, so a replay or a second runner names everything the same way: `item:claude:<native id>` for tool calls and user messages, `item:claude:<message id>#<block index>` for text and thinking blocks, `turn:claude:<uuid of the user message that opened it>`, and `request:claude:<tool use id>`. The block index counts every content block of the model's message, thinking, text and tool use alike. Live it is the stream events' `index`. Read back from Claude Code's records, which hold one block each and repeat the message id, it is the number of earlier records with that id. So the thinking and the text of one message never share an id. `AgentRuntimeID` builds them. Readers treat ids as opaque.
- **Tasks** (crow#1695) are what the harness runs beside a turn and can outlive it: a background command (`shell`), a `monitor`, a `subagent`, a `workflow` or `other`. Each carries its `task_id` and `run_id`, kind, `description`, the launching tool call's `item_id`, `parent_task_id`, `started_at`, a status (`running`, then `completed`, `failed`, `stopped` or `interrupted`), `ended_at`, the harness's `summary`, `usage` (`total_tokens`, `tool_uses`, `duration_ms`), `last_tool_name`, `is_backgrounded`, and `ambient` for housekeeping that is never shown as activity. A description is never a full command line: a command with none of its own is named by its program. Ending the runner ends its live tasks as `interrupted`, and the tool calls that launched them. A command task whose launching call hasn't been seen yet goes by a neutral label (`a command`, `a watch`), since its description may be the command line.
- **The session status row** (`AgentSessionStatus`) is the projection the store keeps per session and the session list reads: run status, the active turn, when work started, the "doing now" line, the pending request, running subagents, the live tasks that outlive their turn (crow#1696), the last error, when the latest turn completed, the latest suggested next message (crow#1734) and when the operator last looked.
- **Capability flags** (`AgentRuntimeCapabilities`) are grouped by turns, streaming, tools, approvals, planning, subagents, input, checkpointing and components (optional, so events stored before it decode as off). For Claude every flag is on except `planning.emits_proposed_plan` and `checkpointing.supported`, which wait for plan mode and checkpoints.
- **Readers are tolerant and producers are strict.** An unknown event type decodes to `.unknown(type:raw:)` and an unknown enum value to `.unknown`, and both re-encode unchanged; unknown keys are ignored. The schema allows only what this version defines. Adding a type, an optional field or an enum value updates the Swift types and the schema together and doesn't change `v`; a change an older reader would misread does.

## Consequences

- **Easier.** Approvals, questions, interrupts and steering become data in a turn instead of keystrokes into a TUI. The UI can show exactly what the agent is doing, from typed events rather than inferred from hooks and a transcript tail. Status, open requests and recent items survive a crowd restart, because they live in the store and the runner outlives crowd.
- **Built in parallel.** The store, the runner, the sidecar mapping, the status derivation and each piece of UI read one contract and one set of fixtures, so they don't wait on each other or invent their own shapes.
- **Harder.** An SDK session has a second kind of process to supervise and reattach, a Node requirement on the host, and an SDK version to keep compatible with the operator's Claude Code. Crow now keeps two records of a conversation: the transcript, which Claude Code owns, and the event store, which Crow owns. They must not disagree about which conversation the session is on, which is why only one runtime owns it at a time.
- **Status has two sources.** Terminal sessions keep deriving status from hooks. SDK sessions derive it from the projections, and their hook events must not fight that.
- **The contract is a public surface.** Every new event type or field goes through the Swift types, the schema and the fixtures at once, and the round-trip tests hold them together.
- **Unchanged.** Terminal sessions, every other harness, the Chat view and its files, and log sync, handoff and resume behave as before.

## Alternatives considered

- **ACP for Claude now** (ADR 0033's decision part 2). Not chosen. Crow's own sidecar gives Crow the whole Claude feature set without waiting on ACP's unstable question path. ACP stays the likely route for other harnesses ([ADR 0050](./0050-terminal-only-agents-verdicts.md) later settled which ones).
- **A sidecar that lives and dies with crowd** (ADR 0033). Not chosen. A crowd restart or upgrade would kill every turn in flight.
- **Events in memory, with the transcript as the only record** (ADR 0033). Not chosen. After a crowd restart there would be no status, no open requests and nothing to replay to a browser, and a retried command could run twice.
- **Running the SDK next to the terminal agent in the same session** (ADR 0033's spike). Not chosen. Two agents can't both own the session's hooks, conversation pointer and transcript; one runtime owns the conversation and the flip moves it.
- **Building on the Chat view.** Not chosen. Chat stays as it is while this is built; the SDK view is separate and can replace it later.
- **One global switch.** Not chosen. A per-session runtime lets the operator try SDK mode on one session and flip back without touching the rest.
- **The spike's event vocabulary as the contract.** Not chosen. It has no stable ids, turns, sequence numbers or subagents, and it clips tool input, so typed rows and a durable store can't be built on it.

## References

- PR: [crow#1640](https://github.com/corveil/crow/pull/1640) (this ADR and the contract).
- Epic: crow#1612. This ADR and the contract: crow#1613. Flag: crow#1614. Packaging: crow#1615. Sign-in: crow#1616. Sidecar events: crow#1617. Runner: crow#1618. Event store: crow#1619. Session status: crow#1621. Completed sessions: crow#1685. Suggested next message: crow#1734.
- Related ADRs: [0001](./0001-tmux-only-terminal-backend.md) (amended here), [0004](./0004-manager-auto-permission-mode.md), [0009](./0009-crowd-sole-authority-clients-only.md), [0011](./0011-agent-handoff-preserves-session-not-chat.md), [0014](./0014-pluggable-coding-agent-adapter.md), [0015](./0015-harness-capability-tiers.md), [0028](./0028-manager-resume-by-id.md), [0033](./0033-agent-sdk-chat-typescript-sidecar.md) (superseded in part).
- Code: [`Packages/CrowCore/Sources/CrowCore/AgentRuntime/`](../../Packages/CrowCore/Sources/CrowCore/AgentRuntime/), [`Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/`](../../Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/), [`Packages/CrowCore/Tests/CrowCoreTests/AgentRuntimeContractTests.swift`](../../Packages/CrowCore/Tests/CrowCoreTests/AgentRuntimeContractTests.swift), and the spike it replaces, [`spikes/agent-sdk-sidecar/`](../../spikes/agent-sdk-sidecar/).
