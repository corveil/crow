# 0050 — The five terminal-only agents: four move to a runtime, and Grok Build replaces Cursor

- **Status:** Accepted
- **Date:** 2026-12-27
- **Deciders:** @dhilgaertner

## Context

Claude Code and Codex run on Crow's SDK runtime ([ADR 0035](./0035-sdk-runtime-for-claude-sessions.md), [ADR 0042](./0042-codex-on-the-sdk-runtime.md)). OpenCode, Cursor, Grok Build, Antigravity and Muse Code run only in a terminal, on the tier [ADR 0015](./0015-harness-capability-tiers.md) froze. The operator wants them run the way Claude Code and Codex are, so that Crow can stop needing a terminal, and said to consider dropping any agent that has no protocol for it.

Five studies looked for one: [#1990](https://github.com/corveil/crow/issues/1990) (OpenCode), [#1991](https://github.com/corveil/crow/issues/1991) (Cursor), [#1992](https://github.com/corveil/crow/issues/1992) (Grok Build), [#1993](https://github.com/corveil/crow/issues/1993) (Antigravity) and [#1994](https://github.com/corveil/crow/issues/1994) (Muse Code). Every agent has at least one protocol Crow could drive. They differ in how well it fits and in how much we know:

| Agent | What the study did | Best protocol it found | Main risk |
|---|---|---|---|
| OpenCode | **Ran** 2.6.7, with a mock model | Its own HTTP server, `opencode serve --stdio` | On a shared database, a turn can run twice |
| Cursor | **Ran** `cursor-agent` 2026.10.01 | ACP, in a mode hidden from `--help` | The vendor folded it into the `grok` CLI |
| Grok Build | Read docs and source | ACP, `grok agent stdio` | 1.x and 2.x are different engines |
| Antigravity | Read docs, terms and issues | ACP, `agy acp` | Many open ACP issues |
| Muse Code | Read the SDK, schema and docs | Meta's own protocol, `muse serve` | Meta hasn't said whether another app may drive it |

The operator approved the verdicts below, and their order, on 2026-12-27 ([#1995](https://github.com/corveil/crow/issues/1995)).

## Decision

**OpenCode, Grok Build, Antigravity and Muse Code move to the SDK runtime, in that order. Cursor doesn't move: Grok Build replaces it. Crow builds one ACP client, on protocol version 1, for the agents ACP fits best: Grok Build first, then Antigravity.**

The work is epic [#2035](https://github.com/corveil/crow/issues/2035). It is filed but not started: the operator says when.

### 1. The verdicts

| Order | Agent | Verdict | How | Waits for |
|---|---|---|---|---|
| 1 | OpenCode | **Move** | Its own server | Nothing |
| 2 | Grok Build | **Move** | The shared ACP client, as its first agent | A live probe ([#2040](https://github.com/corveil/crow/issues/2040)) |
| 3 | Antigravity | **Move** | The same client | A live probe ([#2043](https://github.com/corveil/crow/issues/2043)), and the client working with Grok Build |
| 4 | Muse Code | **Move** (since 2026-12-29: **no for now**, see below) | Its own protocol | A live probe and Meta's terms ([#2045](https://github.com/corveil/crow/issues/2045)) |
| 5 | Cursor | **Drop, once replaced** | Grok Build takes its place | A working Grok Build runner, a check that no other Crow user depends on Cursor, and a separate yes from the operator ([#2047](https://github.com/corveil/crow/issues/2047)) |

- **A probe comes before each runner that was only read about.** If it fails, that agent goes back to the operator and its runner doesn't start.
  - *Muse Code ([#2045](https://github.com/corveil/crow/issues/2045), 2026-12-29):* the operator decided **no for now**, so its runner ([#2046](https://github.com/corveil/crow/issues/2046)) doesn't start. The probe wasn't run: policy blocks `meta.ai` on the Mac it was to run on, and Meta still hasn't said whether another app may drive Muse on a person's subscription. Muse Code stays in the terminal. Decision 3 still names the protocol to use if this is reopened ([details](../agent-harness-matrix.md#muse-code-no-for-now-2026-12-29)).
- **Installing or signing in to an agent's CLI needs the operator's yes each time.** These verdicts don't cover it.
- **Cursor's terminal adapter stays as it is until then.** If Grok Build doesn't fit, `cursor-agent acp` is a fallback that would need a new decision.

### 2. One ACP client, on version 1

**Grok Build and Antigravity share one client.** Connection, turns, streaming, tool rows, approvals, cancel, resume and model choice are written once. Each agent adds a profile: how to start it, its oldest accepted version, its permission modes, its vendor methods, its sign-in check and its capability set.

**The client asks for ACP version 1 and refuses any other answer.**

- All five agents answer with version 1, even when asked for version 2. So do most others: 2 of the 43 agents in the [ACP registry's probe of 2026-12-27](https://github.com/agentclientprotocol/registry/blob/main/.protocol-matrix/latest.md) speak version 2, and neither is one of these.
- Version 2 is in beta (`schema-v2.0.0-beta.9`, 2026-12-22), and it changes how a prompt's end is reported.
- Version 1 has what Crow needs most. Questions became part of it on [2026-07-24](https://agentclientprotocol.com/announcements/elicitation-stabilized).
- ACP's own advice is that a client support both versions. **Look again when version 2 is stable and one of our ACP agents speaks it.** Version checks stay in the connection code, so version 2 can be added beside version 1.

**What ACP version 1 lacks, the runner or the agent's profile covers.** It has no queue, so the runner holds one, as it does for Codex. It has no steering of its own: Grok Build has a vendor method, and Antigravity takes a second prompt as a steer. Token counts and subagent detail vary by agent, and the capability set says what is missing.

**Crow's brief goes in ACP's `systemPrompt` field when the agent advertises it.** The brief is the text that tells an agent how to ask the operator a question. The field has been part of version 1 since [2026-11-06](https://agentclientprotocol.com/announcements/client-system-prompt-stabilized). It is optional, and a client must not send it to an agent that doesn't advertise `sessionCapabilities.systemPrompt`. No study checked whether Grok Build or Antigravity does, so their probes do.

- **Advertised:** the client sends the brief in `append` mode, which adds to the agent's own instructions, when it creates a session and again each time it loads or resumes one.
- **Not advertised:** the client puts the brief in the session's first message, as a text block of its own, and again in the first message after each load or resume. The view doesn't show it as the operator's words. This is weaker: the agent reads it as part of a user's message, and a compaction can drop it. The probe checks whether it survives one, and whether the client can tell that one happened.
  - *Probe result for Grok Build ([#2040](https://github.com/corveil/crow/issues/2040), 2026-12-29):* it doesn't advertise the field, and the text block didn't work: a real model on 2.0.31 followed it in 0 of 18 replies, and a compaction dropped it. Grok's own `_meta.rules` field was followed in 18 of 18, so its profile should use that. The text block stays the fallback for an agent with no such field ([details](../agent-harness-matrix.md#grok-build-over-acp-probed-2026-12-29)).
  - *Probe result for Antigravity ([#2043](https://github.com/corveil/crow/issues/2043), 2026-12-29):* it doesn't advertise the field either, and has one of its own, `_meta.antigravity.systemPrompt.append`. A real model followed an instruction sent that way in 24 of 24 replies, and one sent as a text block in 24 of 24, across a compaction and a resume. Its profile should use the field, which stays in place without being sent again after a compaction ([details](../agent-harness-matrix.md#antigravity-over-acp-probed-2026-12-29)).
- **Either way,** the brief leaves out the permission mode, which can change mid-session. Codex's brief includes it, because Codex takes a new one with any turn.

An agent that doesn't advertise the field can still move. Its questions may be harder to answer from the Inbox, and the probe's verdict says so.

**A rejection can't carry a message.** In version 1 the answer to an approval is one of the agent's own options, or `cancelled`. The runner reports `supports_feedback: false`, and a decline sent with a reason is refused, as on most of Codex's approvals. The operator declines, then sends the reason as an ordinary message.

### 3. OpenCode and Muse Code use their own protocols

Both also speak ACP, and one client for all four would be less code. Their own protocols are worth the extra:

| | Lost by going through ACP |
|---|---|
| OpenCode | Its built-in queue, a message sent with a rejection, changing permission rules mid-session, and a place for Crow's brief |
| Muse Code | Steering, plan mode, and any promise of compatibility: Meta calls its ACP mode experimental |

OpenCode takes the brief as a session instruction entry, and Muse Code as `developerPrompt`. Muse's replaces the developer text from the user's own settings, so its probe checks how to keep both.

ACP stays the fallback for both. Decision 2's rules for the brief and for rejections would then apply to them too.

### 4. Rules for every new runner

ADR 0042's choices for Codex carry over:

- **One agent process per session,** as a child of that session's runner. The runner stops it, and doesn't rely on it exiting by itself.
- **The operator's own CLI and sign-in.** A new runner never reads an agent's credentials, and never calls a method that returns them. OpenCode and Grok Build both have one.
- **A gateway key never reaches a command the agent runs.** If that can't be shown for an agent, a session in a gateway workspace is refused with a reason. It never goes straight to the vendor in silence.
- **An oldest accepted version,** checked before a session starts, and set to a version somebody ran.
- **Work sessions first.** Reviews, jobs, Managers and switching runtimes follow in their own tickets. A review needs proof that nothing in the PR's clone loads.

### 5. Two choices for OpenCode

The study left these open and recommended an answer to each. The operator's approval named the agents and their order, not these two, so they are decided here and [#2036](https://github.com/corveil/crow/issues/2036) tests them.

**Crow gives OpenCode its own database** (`OPENCODE_DB`). OpenCode has no lock on a session. On the user's database, its background service ran a turn a second time while Crow's server was still running it ([anomalyco/opencode#51213](https://github.com/anomalyco/opencode/issues/51213), open). The cost is that sign-ins live in the database, so Crow's needs its own, and a plain `opencode` won't list Crow's sessions.

**`auto` isn't offered on OpenCode.** It has no sandbox and no automatic reviewer, so `auto` would mean running everything unasked.

**Running without asking stays possible, as a separate choice.** The study asked for that, and [#2039](https://github.com/corveil/crow/issues/2039) builds it for jobs and Managers. It is off until the operator turns it on for OpenCode, and its help text says there is no sandbox. The existing auto-permission settings don't turn it on. That matters most for a Manager, which starts in `auto` by default on Claude Code and Codex ([ADR 0004](./0004-manager-auto-permission-mode.md)): on OpenCode it starts in `default` and asks, until the operator makes this choice. Work sessions and reviews don't get it.

| Crow's mode | On OpenCode |
|---|---|
| `plan` | Edits are denied. Commands ask. |
| `default` | Edits, commands and reads outside the project ask. |
| `acceptEdits` | Edits in the project are allowed. The rest asks. |
| `auto` | Not offered. A session whose settings ask for it starts in `default` and says so, unless the operator has made the separate choice above for jobs or Managers. |
| `dontAsk` | Anything that would ask is denied. |

### 6. What still needs the terminal

Removing the terminal is a separate decision, which the operator has put off. When it comes up, these stand in the way:

1. **These five agents,** until each has moved or gone. With Muse Code a no for now, it is one that stays.
2. **The default.** The SDK runtime is experimental and off unless turned on.
3. **The fallback.** A runner that keeps failing, and turning the SDK runtime off, both move a session to a terminal. So does handing an SDK session to another agent.
4. **Signing in.** Codex, and the agents here, sign in with a command run in a terminal. It needn't be one of Crow's.
5. **Features that exist only there:** Claude Code's remote control and Crow's opt-in auto-compact ([`agent-runtime.md`](../agent-runtime.md)).

Shell tabs are terminals too, but they don't run an agent, so nothing here decides about them.

### 7. OpenCode's reviews and switching, as built

[#2039](https://github.com/corveil/crow/issues/2039) built the rest of OpenCode on 2.6.7, and found these.

**A review needs more than OpenCode's own switch.** `OPENCODE_CONFIG_PROJECT_DISABLE=1`, which OpenCode doesn't document, keeps out the clone's config, plugins, MCP servers, agents, commands, skills and root `AGENTS.md`. Three ways in were left. The `read` tool adds a nested `AGENTS.md` or `CLAUDE.md` beside the file it reads, and a compaction keeps recent messages word for word with that text in them: the runner takes the first out of each request and has a compaction keep no recent message. A relative `skills` path in the user's own config points into the clone, and the start check catches that one: at each start the runner asks the server what it loaded, and refuses the review if any of it came from the clone. A later OpenCode that renames the switch is refused, not trusted. So an OpenCode review whose start fails or is refused never falls back to a terminal, where the clone's config would load. One that only takes the SDK runtime by default does get a terminal where the host check says OpenCode can't run here, the rule Codex's reviews have.

The check sees what OpenCode reports. That the nested files stay out rests on a field OpenCode puts on their messages (`metadata.instruction`), which no answer of its server shows. Only the live test does (`opencode-live.test.mjs`, a hostile clone), and CI has no OpenCode, so it is run by hand on each new OpenCode release.

**Running without asking is `auto`.** The choice in section 5 is two settings, one for jobs and one for Managers. With one on, that kind's sessions start in `auto`, which allows everything. With it off, `auto` is refused, or becomes `default` with a notice when only a setting asked for it. Turned off again, a session in `auto` goes back to `default` for its next turn.

**Switching is refused.** Section 5 put Crow's sessions in a database of their own, so a terminal OpenCode can't resume them, nor the other way round. Pointing the terminal at Crow's database instead would bring back [anomalyco/opencode#51213](https://github.com/anomalyco/opencode/issues/51213): two servers can run one session's turn twice. When OpenCode locks a session, this can be decided again.

## Consequences

- **Crow goes from two runners to five:** Claude Code, Codex, OpenCode, ACP and Muse Code. Each follows an outside project that changes often. (Four while Muse Code is a no.)
- **The size is estimated, not measured.** Codex's runner is about 5,700 lines without tests. The studies expect about half of that for OpenCode, 1,000 to 1,500 lines for Grok Build on top of the shared client, about 3,000 for Muse Code, and a small part of the total for Antigravity. They disagree on the shared client with its first agent: a third to a half of Codex in one, about all of it in another.
- **Parts of this may not hold.** Three of the four agents that move were only read about. The probes are there to find that out before their runners are written.
- **People who use Cursor will have to switch** to the `grok` CLI. Whether their old conversations carry over isn't known, and the Grok Build probe checks it.
- **OpenCode users sign in twice,** once for themselves and once for Crow.
- **The terminal tier stays frozen.** Until an agent moves, its terminal gaps are recorded in the [matrix](../agent-harness-matrix.md), not fixed.

## Alternatives considered

- **One ACP client for all of them, OpenCode and Muse Code included.** Less code, but both lose controls Crow has today for Claude Code and Codex (decision 3).
- **No ACP client, and a runner per agent.** The Grok Build and Antigravity studies both say their agent isn't worth a Codex-sized runner alone.
- **ACP version 2 now, falling back to version 1,** as [#1636](https://github.com/corveil/crow/issues/1636) planned. None of these agents speaks it, so the version 2 half would have nothing to run against.
- **A Cursor runner.** It would target the half of the product the vendor is retiring. Cursor's SDK is active, but by design it has no approvals a person can answer.
- **Drop Antigravity and Muse Code.** Neither is installed on the operator's Mac. The operator chose to move both.
- **Drop the terminal-only agents now.** Users of those agents would lose them before a replacement works.

## References

- Ticket: [#1995](https://github.com/corveil/crow/issues/1995). Epic: [#2035](https://github.com/corveil/crow/issues/2035). Parent: [#1636](https://github.com/corveil/crow/issues/1636).
- Studies: [#1990](https://github.com/corveil/crow/issues/1990), [#1991](https://github.com/corveil/crow/issues/1991), [#1992](https://github.com/corveil/crow/issues/1992), [#1993](https://github.com/corveil/crow/issues/1993), [#1994](https://github.com/corveil/crow/issues/1994)
- Related ADRs: [0014](./0014-pluggable-coding-agent-adapter.md), [0015](./0015-harness-capability-tiers.md), [0030](./0030-codex-through-the-workspace-gateway.md), [0035](./0035-sdk-runtime-for-claude-sessions.md), [0042](./0042-codex-on-the-sdk-runtime.md)
- ACP: [version 2 migration guide](https://agentclientprotocol.com/protocol/v2/migration), [registry](https://github.com/agentclientprotocol/registry)
- Code: [`Packages/CrowDaemon/agent-runtime/`](../../Packages/CrowDaemon/agent-runtime/), [`SDKRuntimeSettings.swift`](../../Packages/CrowCore/Sources/CrowCore/Models/SDKRuntimeSettings.swift)
