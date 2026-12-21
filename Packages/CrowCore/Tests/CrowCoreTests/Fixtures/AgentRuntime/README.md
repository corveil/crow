# Agent runtime contract fixtures

Golden data for the SDK runtime's event contract ([ADR 0035](../../../../../../docs/adr/0035-sdk-runtime-for-claude-sessions.md)). The Swift types are in `Packages/CrowCore/Sources/CrowCore/AgentRuntime/`, and `AgentRuntimeContractTests.swift` keeps them, these files and the schema in step. The sidecar's Node tests read the same files by relative path; don't copy them.

| File | What it is |
|---|---|
| `schema.json` | JSON Schema 2020-12 for one event, strict: every type, field and enum value of contract version 1, nothing else. Also defines `capabilities` and `session_status`. |
| `capabilities-claude.json` | `AgentRuntimeCapabilities.claude`. |
| `capabilities-codex.json` | `AgentRuntimeCapabilities.codex` (crow#1868): Claude's set without file-read approvals or components. |
| `status-row.json` | One `AgentSessionStatus` row, with the harness and capabilities of its latest `session.started`. |
| everything else | One scenario each: an array of events in order, as a producer emits them. |

Every scenario validates against `schema.json` (the Swift tests check this on every CI lane) except `unknown-event.json`, which holds an event type this version doesn't define (and the `seq` / `session_seq` a store adds), to show that readers keep what they don't know.

`truncated-tool.json` was cut with **test caps**: 512 bytes for a tool input and 256 for output text, not the real 1 MiB and 256 KiB. Its originals are a `Write` of `let value = "crow"\n` 64 times and a `cat` printing `ok N - case N\n` for N = 1…60. Run the producer's cutting code with those caps on those originals to compare; `AgentRuntimeLimits.cappedToolInput` / `cappedOutputText` is the reference.

`file-changes.json`, `command-output.json`, `web-tools.json`, `file-reads.json`, `mcp-tool.json` and `task-progress.json` (crow#1628) hold one scenario per kind of typed tool row, with each tool's structured `result` where it has one: an Edit with diff hunks, a Write that creates a file, a MultiEdit with none (so a reader diffs its input), a NotebookEdit, a build whose stdout has ANSI colors and whose stderr has a warning, a failed `false`, a WebSearch whose links include a `javascript:` URL, a WebFetch, Read, Grep, Glob and LS, an MCP tool whose result has an image, and a TodoWrite list two of five done. `tool-result-flags.json` holds the results that change what a row may claim: a command whose stdout is an image and one whose stdout only repeats its result text (neither keeps a `result`), an Edit held for review (`staged`), an Edit whose diff timed out and a Write over a file too large to diff (`diff_unavailable`), and a Write that changed nothing. The web UI's `agent-tools.test.js` replays them.

`imported-history.json` (crow#1686) is what a runner started with `import_history` sends before anything live: a conversation's earlier turns, read back from Claude Code's transcript (`Packages/CrowDaemon/agent-runtime/fixtures/transcripts/imported-history.jsonl`, two prompts with thinking, a failed Bash, an Edit and a Task called in parallel). Each turn's `turn.started` already carries its final status, both turn events carry `imported: true`, and every `at` is the record's own time. There is no `session.started`: no query runs yet.

`component.json` (crow#1638) holds the components the agent shows with Crow's `show_component` tool: a call whose result shows a CI queue (rows with status chips and buttons, one row with an empty button list the sidecar leaves out, and a button below the rows), a call the tool refused (an unknown field) that shows nothing, and, in the next turn, opened by the text of one of the first component's buttons, the same key shown again with a row changed. Each `component` item comes right after its call's final snapshot and is named for its tool use (`AgentRuntimeID.component`). The web UI's `agent-components.test.js` replays it.
`background-tasks.json` (crow#1695) follows one turn that starts a background Bash (`make parity`), a Monitor and a background subagent, with an ambient watcher beside them. The turn closes while all four run. The subagent ends and wakes Claude: that turn's `turn.started` carries `cause`, and in it Claude stops the Monitor (`stopped`, its call `interrupted`). The background set empties before the Bash's notification arrives; the notification still ends it as `completed`, its call takes the summary, and the next wake names it. Its SDK input (`fixtures/sdk/background-tasks.ndjson`) keeps the frame order of a recorded Claude Code 2.1 session.

`prompt-suggestion.json` (crow#1734) is two turns, each followed by Claude Code's guess at the operator's next message (`suggestion.updated`, after the turn's `turn.completed`, naming that turn). The operator sends the first suggestion as the second message: its `turn.started` is where a reader drops it. Its SDK input (`fixtures/sdk/prompt-suggestion.ndjson`) has each `prompt_suggestion` after its turn's `result`, as the Agent SDK sends it.

In `thinking-and-bash.json`, one model message holds a thinking block (`#0`), a text block (`#1`) and the Bash tool use (block 2): a block index counts every block of the message, never a position within one record.

Optional fields are left out, never `null`. Ids follow `AgentRuntimeID`. The files are edited by hand: when the contract changes, change the Swift types, `schema.json` and the fixtures in the same commit.
