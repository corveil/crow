# Agent runtime contract fixtures

Golden data for the SDK runtime's event contract ([ADR 0035](../../../../../../docs/adr/0035-sdk-runtime-for-claude-sessions.md)). The Swift types are in `Packages/CrowCore/Sources/CrowCore/AgentRuntime/`, and `AgentRuntimeContractTests.swift` keeps them, these files and the schema in step. The sidecar's Node tests read the same files by relative path; don't copy them.

| File | What it is |
|---|---|
| `schema.json` | JSON Schema 2020-12 for one event, strict: every type, field and enum value of contract version 1, nothing else. Also defines `capabilities` and `session_status`. |
| `capabilities-claude.json` | `AgentRuntimeCapabilities.claude`. |
| `status-row.json` | One `AgentSessionStatus` row. |
| everything else | One scenario each: an array of events in order, as a producer emits them. |

Every scenario validates against `schema.json` except `unknown-event.json`, which holds an event type this version doesn't define (and the `seq` / `session_seq` a store adds), to show that readers keep what they don't know.

Optional fields are left out, never `null`. Ids follow `AgentRuntimeID`. The files are edited by hand: when the contract changes, change the Swift types, `schema.json` and the fixtures in the same commit.
