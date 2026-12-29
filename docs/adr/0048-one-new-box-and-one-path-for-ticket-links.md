# 0048 — One New box starts anything, and a ticket link has one path

- **Status:** Accepted
- **Date:** 2026-12-26
- **Deciders:** @dhilgaertner

## Context

By December 2026 Crow had a way to start work for each kind of thing you might have in hand. The sidebar's **+** opened a draft for a request with no ticket. ⌥-click opened a New Manager dialog. The Ticket board started issues, the Reviews board started reviews, and `spawn-child --pr` was the only way to work on a pull request of your own. Each had its own pickers, its own failure handling and its own idea of which agent to run, and only the CLI could start Codex without a ticket.

A ticket link also had two paths. [ADR 0041](./0041-deterministic-dispatch-primary-manager-not-a-target.md) moved URL dispatch into `crowd` behind an experimental flag, and with the flag off the same click typed `/crow-workspace <url>` into the primary Manager. The flag also locked the primary Manager and put the dispatch log where its terminal was ([#1805](https://github.com/corveil/crow/issues/1805)), so turning on the better path cost you your main conversation. Nobody should have to choose between the two ([#1971](https://github.com/corveil/crow/issues/1971)).

## Decision

**Crow has one New box that starts anything, and a ticket link has one path: `crowd` runs `start-work`.**

- **There is no flag and no lock.** `deterministicDispatch` is gone from the config, the CLI and Settings, and an old value is ignored. Nothing types `/crow-workspace` into the primary Manager. The primary's conversation is an ordinary one: `crow send`, Manager jobs and Scratch reach it again. The dispatch log is a page of its own (added 2026-12-29: with the `manager.openList` trial on, the Manager pill opens a list of open sessions and failed starts, with a button to the conversation; it is a view, and neither the second path nor the lock comes back). A failed setup still opens a Manager with the error, by ADR 0041's rules.
- **New decides from what is in the box.** Text with a repo is `spawn-child` with no parent; text with **No repo** is `create-manager`; an issue link is `work-on-issue`; a pull request link is `start-review`, or `spawn-child --pr` when it is yours. These are the verbs the boards and the CLI use. New adds none of its own that starts a session.
- **It says so before Start.** `start-preview` reads the link and answers what it is, whose it is, where it would be set up and which live session already has it. It creates nothing, and the start makes its own checks again, so a stale preview costs a sentence and never a session.
- **Only a text that is nothing but a link is a link.** "Fix `<link>`" is a request that names one.
- **The agent choice is four optional params on the verbs that start sessions**: `agent_kind`, `model`, `effort` and `permission_mode` (`AgentStartChoice`). A model, an effort and a mode belong to the SDK runtime, so a session that would run in a terminal refuses them instead of dropping them. An agent asked for that the machine can't start is refused by the verbs that start work, never swapped for the configured one. `start-work` checks all four before it clones or makes anything, and that refusal opens no Manager. MCP callers can't send them: how much an agent may do unasked is the operator's choice.
- **A failed start keeps your text.** `work-on-issue` takes `wait`, so New hears that a setup failed and can name the Manager finishing it. Every other caller still gets its answer at once.

This supersedes the flag and the lock in ADR 0041. Its rules for failures, clones and `/crow-workspace` stand.

## Consequences

- A start costs no model turn in the primary, whichever way it is made, and the primary can be used while starts run.
- CROW-1501's `auto-dispatch` Managers go too. They kept a cold primary from rebuilding its cache for a dispatch, and no dispatch reaches it now.
- `/crow-workspace` still works in any Manager, for descriptions, several repos, or because you like asking.
- `work-on-issue` no longer takes the Manager lane in `crowd`: a waited-for start would hold up every other one. The dispatcher's own limit of three holds instead. A waited-for start also takes its `/rpc` permit from a pool of its own, so a tab with many of them still gets its other calls answered.
- MCP `start_work` still honours **Block MCP writes** on the primary Manager, though nothing is typed there. Operators already use it to turn the tool off, and dropping it would widen access without anyone asking.
- The four options grow every verb that starts a session. They share one parser, one check and one CLI option group.
- New offers Claude and Codex. The other harnesses start as before: from Settings' defaults, or `--agent` on the CLI.
- A model list comes from the last SDK session that reported one. Before any has, Claude shows its aliases and Codex shows only its default.

## Alternatives considered

- **Keep the flag, default it on.** Rejected: two paths for one click drift, and the old one's only advantage was that it existed.
- **Keep the lock without the flag.** Rejected: it protected the primary from automated input, and there is none left to protect it from.
- **One new `start` verb that takes anything.** Rejected: it would repeat what four verbs do and hide which one ran. The routing is a few lines in the client, and each verb keeps its own refusals.
- **Let a model decide what the text means.** Rejected: whether a text is a link is a fixed rule, and mechanics belong in `crowd` ([ADR 0040](./0040-judgment-in-skills-mechanics-in-crowd.md)).
- **Drop a model or mode the session can't take.** Rejected: you would find out from the way the agent behaves.

## References

- Ticket: [#1988](https://github.com/corveil/crow/issues/1988), part of [#1971](https://github.com/corveil/crow/issues/1971).
- Related ADRs: [0041](./0041-deterministic-dispatch-primary-manager-not-a-target.md) (superseded in part), [0004](./0004-manager-auto-permission-mode.md), [0019](./0019-read-only-mcp-server.md), [0040](./0040-judgment-in-skills-mechanics-in-crowd.md).
- Code: `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/new-box.js`, `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/quick-spawn.js`, `Packages/CrowEngine/Sources/CrowEngine/StartPreview.swift`, `Packages/CrowEngine/Sources/CrowEngine/AgentStartChoice.swift`, `Packages/CrowEngine/Sources/CrowEngine/DeterministicDispatcher.swift`.
