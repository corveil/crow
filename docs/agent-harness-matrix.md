# Coding-agent harness capability matrix

Crow can drive several coding agents ("harnesses") through one adapter protocol,
[`CodingAgent`](../Packages/CrowCore/Sources/CrowCore/Agent/CodingAgent.swift):
**Claude Code**, **Cursor**, **OpenAI Codex**, **OpenCode** (anomalyco/opencode, once sst/opencode),
**Grok Build** (xai-org/grok-build), the Tier-2 **Antigravity** (Google's
`agy` CLI), and the Tier-2 **Muse Code** (Meta's `muse` CLI). Claude Code is the reference implementation and the default; the
others ship with deliberate gaps, and Antigravity / Muse ship as **Tier-2 /
experimental** (closed-source, and as Crow runs them they use the vendor's own
sign-in and models — see their sections below).

This page is the living reference for **what each harness can do and why the
gaps exist**. The *architecture* of the adapter is
[ADR 0014](adr/0014-pluggable-coding-agent-adapter.md); the *rationale for the
gaps* (capability tiers + phased parity) is
[ADR 0015](adr/0015-harness-capability-tiers.md). When you change a harness's
capabilities, update this table in the same PR.

> **Terminal tier frozen (2026-12-10).** Every Crow session is moving to the
> SDK runtime ([#1612](https://github.com/corveil/crow/issues/1612),
> [ADR 0035](adr/0035-sdk-runtime-for-claude-sessions.md)), and terminal-only
> work has stopped. This page describes harnesses run as TUIs in tmux panes, so
> its cells are now a record, not a work list. A terminal-only gap is corrected
> here when a cell is wrong and is not filed as a ticket. New gap tickets are
> only for the SDK path.
> [ADR 0015](adr/0015-harness-capability-tiers.md#terminal-tier-frozen-2026-12-10)
> has the rule and what an audit checks now. Codex has moved since. What happens to
> the other five is in
> [Running without a terminal](#running-without-a-terminal-the-sdk-runtime).

> **Scope.** "Harness" here means a *coding agent* (`CodingAgent` /
> `AgentKind`). Do not confuse it with the *task/code provider* abstraction
> (`TaskBackend` / `CodeBackend` for GitHub / GitLab / Jira), which is
> a separate axis governed by [ADR 0005](adr/0005-task-and-code-backend-protocols.md).
> A session pairs one harness with one (or two) providers.
>
> The **MCP** row below is likewise about a harness *consuming* MCP servers the
> user configured. `crowd` also *serves* a read-only MCP surface of its own
> ([docs/mcp.md](mcp.md), [ADR 0019](adr/0019-read-only-mcp-server.md)) — the
> opposite direction on the same wire, and not a harness capability.

## The matrix

| Dimension | Claude Code | Cursor | Codex | OpenCode | Grok Build | Antigravity (Tier-2) | Muse Code (Tier-2) |
|---|---|---|---|---|---|---|---|
| Binary token (`launchCommandToken`) | `claude` | `cursor-agent` ✅ (alias `agent` ⚠️ collides with grok-build) — identity-probed; a `cursor-agent` that Cursor switched to **Grok Build 2.0** (`update --channel grok`) is detected and shown disabled (CROW-1571) | `codex` | `opencode` | `grok` ⚠️ collision (`grok-cli`) — identity-probed | `agy` ✅ low collision | `muse` ⚠️ collision (Muse Sequencer) — identity-probed |
| Registered at boot | **always** (default out of the box) | only if binary found | only if binary found | only if binary found | only if binary found | only if binary found | only if binary found |
| Resume / continue | ✅ `--continue` | ✅ `--continue` (job/review restart, #829); `agent persist` evaluated and **declined** (CROW-1175 — TTY-detach, no-ops in `$TMUX`) | ✅ `resume <id>` of the session's own thread (recorded id, else newest same-cwd non-subagent rollout under the launch's provider, else fresh; CROW-1542). Was `resume --last`, which reopened subagent / other-worktree threads | ⚠️ `--continue` re-enters TUI, no history | ✅ `-c`/`-r` (run-then-`-c`; job/review restart) | ⚠️ `-c` (machine-global most-recent; no per-run id, FR #7) | ⚠️ `muse resume` after `muse exec --prompt-file` (workspace-scoped; `--session-id` unused — needs-eval) |
| Remote control | ✅ native `--rc --name` | ⚠️ faked via `crow send` paste (`agent persist` is not native RC — CROW-1175) | ⚠️ faked via `crow send` paste (native `remote-control` unwired — see below; paste re-verified into the main composer on 0.172.0 with the TUI workspace on, CROW-1521) | ⚠️ faked via `crow send` paste | ⚠️ faked via `crow send` paste (native 2.0 `/remote` is machine-global, declined CROW-1573; native ACP `grok agent serve` deferred) | ✅ native session-scoped `--remote-control` on interactive launches (ADC-guarded, no `--name`; CROW-1428) | ⚠️ faked via `crow send` paste (no native RC) |
| Auto-permission | ⚠️ `--permission-mode auto` (the one-time question before the first extra-workdir Read, 2.1.257–2.1.338, was removed in 2.1.339, #1673; with `blockReadsOutsideWorkingDirectories` on, outside Reads are still blocked and outside-path Bash asks ≥ 2.1.327, CROW-1523, and Crow warns at launch, CROW-1527; `--permission-prompts none` is print-mode only — declined CROW-1215; behind a gateway ≥ 2.1.319 needs the server-side check — Corveil forwards it, gateway launches export `CLAUDE_CODE_AUTO_MODE_SERVER=1`, CROW-1426) | ✅ `--force --approve-mcps` (Run Everything, #829; `--auto-review` declined — stalls on an approval card and loses to a persisted Run Everything, CROW-1345) | ✅ `-a never -s workspace-write` (`.job`, interactive); ⚠️ `.review` routes approvals to Auto-review (`approvals_reviewer=auto_review`, ≥ 0.166.0, CROW-1406), but the clone's folder-trust screen (once per PR) and Crow's unseeded hook-trust screen (per session, once trusted) still need a person | ⚠️ runtime-probed `--auto`, `.job` only | ✅ `--always-approve` + hard `--deny` (`rm -rf /` literals) on `.work`/`.job` when Crow Auto is on (CROW-1037); reviews stay human-gated | ✅ Auto mode via `--settings '{"agentMode":"auto"}'` on `.work`/`.job`/Manager (CROW-1427; `--mode auto` is a silent no-op on 1.5.5); reviews keep the user's mode; never `--dangerously-skip-permissions` | ⚠️ `--disable-approval` (sandbox stays; **never** `--yolo` / `--disable-sandbox`) on `.job`/`.review`/Manager when auto-perm is on |
| Hooks transport | per-worktree `.claude/settings.local.json` | per-worktree `.cursor/hooks.json` (#829) | per-worktree `.codex/hooks.json` (CROW-1060; `config.toml` `[features] hooks = true` enables the subsystem). ⚠️ **Not loaded in a linked worktree** (every `.work`/`.job` session): Codex reads the main clone's `.codex/hooks.json` instead (openai/codex#21969, #1669; terminal tier frozen, not fixed) | per-worktree `.opencode/plugins/crow-hooks.js` (CROW-831; global `~/.config/opencode/plugins/` fallback self-suppresses) | per-worktree `.grok/hooks/crow.json` | per-worktree `.agents/hooks.json` (#860) | per-worktree `.muse/hooks.json` (Claude-compatible schema, which Meta now documents, #1994; not run against a real binary) |
| Hook → session scope | ✅ per-session UUID | ✅ per-session UUID (#829) | ⚠️ per-session UUID written (CROW-1060; notify bridge retired), but never read in `.work`/`.job` linked worktrees, so those sessions get no hook-driven state (#1669) | ✅ per-session UUID (CROW-831) | ✅ per-session UUID | ✅ per-session UUID | ✅ per-session UUID (baked into the command) |
| Hook async delivery | ✅ `PostToolUse*` async | ⚠️ declared, timing unverified | ✅ `PostToolUse` async, **gated on `codex ≥ 0.148.0`** (older → sync; CROW-999/1060) — timing safe by construction (CROW-1065); **`Interrupt` stays sync** (CROW-1177; mutates completion). Moot in `.work`/`.job` linked worktrees, where no Codex hook loads (#1669) | ⚠️ names verified, timing unverified | ❌ sync-only (async support unverified) | ❌ no `async` in Antigravity's schema — all sync | ❌ sync-only (async field unverified; declaring one risks a parse failure) |
| MCP (e.g. Jira) | ✅ `jira` MCP server via `~/.claude.json` | ✅ `jira` bridged into `~/.cursor/mcp.json` (#829) | ✅ mirrored from `~/.claude.json` into `config.toml` | ✅ mirrored from `~/.claude.json` into `opencode.json` (CROW-831) | ✅ mirrored from `~/.claude.json` into `~/.grok/config.toml` (CROW-1205) | ✅ mirrored from `~/.claude.json` into `~/.gemini/config/mcp_config.json` (CROW-1207) | ✅ mirrored from `~/.claude.json` into `~/.config/muse/settings.json` (CROW-1209) |
| Review (`/crow-review-pr`) | ✅ slash-command | ✅ inlined skill body | ✅ inlined skill body | ✅ inlined skill body | ✅ inlined skill body (human-gated) | ✅ inlined skill body (#902) | ✅ inlined skill body (#1033); strip-not-trust |
| Crow's skills in a session | ✅ `--plugin-dir` / SDK `plugins` (crow#1989) | ❌ | ✅ plugin cache + `-c` / `skills/extraRoots/set` (crow#1989) | ❌ | ❌ | ❌ | ❌ |
| Initial-prompt injection | ✅ prompt-file contents as argv + deferred paste | ✅ job/review, `--`-separated (CROW-968); handoff launcher auto-wired (#829); `.work` bare | ✅ `.job` + `.review` (prompt-file contents as argv) | ✅ run-then-`--continue` | ✅ positional `[PROMPT]` (`.work` seed, CROW-1144); run-then-`-c` (`.job`/`.review`) | ✅ `-p "$prompt"` (`.job`/`.review`, #902); `.work` bare | ✅ `muse exec --prompt-file` then `muse resume` (`.job`/`.review`); `.work` bare TUI |
| Gateway env / trust seed / telemetry | ✅ Claude special-case | ⚠️ trust seed only (`--trust`, per-launch, every kind) | ⚠️ trust seed (`[projects."…"]` in `config.toml`) + gateway **opt-in per gateway** (`-c` provider overrides → Corveil `/v1/responses`, CROW-1407 / ADR 0030); no telemetry | ❌ | ⚠️ trust seed only (`[folders."…"]` in `~/.grok/trusted_folders.toml`) | ❌ | ⚠️ trust seed only (`--trust-workspace`, per-launch, withheld from `.review`) |
| Rename passthrough (`/rename`) | ✅ | ✅ | ✅ | ✅ | ✅ (alias `/title`) | ❌ unverified on v1.1.7 (opt-out `nil`) | ❌ unverified (documented slash set has no `/rename`; opt-out `nil`) |
| Interactive TUI uses alt screen (`smcup`) | ✅ Claude Code requests it | ❌ inline renderer — unified 50k scrollback like a shell (CROW-1010) | ❌ **verified** inline (`alternate_on=0`, 0.141.0, CROW-1001); 0.157+ defaults to an alt-screen transcript it won't mouse-scroll under `mouse off`, so Crow launches `--no-alt-screen` (CROW-1319); re-verified inline on 0.172.0 with the default-on TUI workspace, whose command center opens only on `←` (CROW-1521) | ❌ unverified; inherits inline default | ❌ unverified; inherits inline default | ❌ unverified; inherits inline default | ❌ unverified; inherits inline default |
| Self-host / local models | provider-dependent | provider-dependent | provider-dependent | provider-dependent | ✅ `config.toml` `[model.*]` → any OpenAI/Anthropic-compatible or local (Ollama) endpoint | ❌ not wired — closed-source, Google sign-in; a gateway URL exists, other models not known (#1993) | ❌ not wired — closed-source, Meta sign-in or `META_API_KEY`; its endpoint is configurable, other models not known (#1994) |

Legend: ✅ full · ⚠️ partial / faked / unverified · ❌ not supported.

> **The grid is Crow's status, not upstream capability.** A ❌/⚠️ means *Crow
> doesn't wire it up* — the upstream CLI may already support it. The
> [harness capability gap audit](agent-harness-gap-audit.md) ([#828](https://github.com/corveil/crow/issues/828))
> re-checked every gap against current upstream (Cursor `2026.07.23`, Codex
> `0.141.0`, OpenCode `1.17.10`+); several now have an upstream flag and a
> spin-off closure ticket. **Cursor's row landed in [#829](https://github.com/corveil/crow/issues/829)**
> (resume, auto-permission `--force --approve-mcps`, per-worktree hooks, `jira`
> MCP bridge), **Codex's in [#830](https://github.com/corveil/crow/issues/830)**,
> and **OpenCode's in [#831](https://github.com/corveil/crow/issues/831)** (MCP
> mirror + per-worktree `.opencode/plugins/` UUID hooks); any cell still ❌/⚠️
> stays at Crow's real status until its ticket lands:
>
> | Gap (grid row) | Now available upstream | Closure ticket |
> |---|---|---|
> | Resume / continue | Codex `resume --last`, OpenCode `--continue` (history caveat already closed by #547) | #830 ✅ / #831 ✅ landed — Cursor ✅ landed #829 |
> | Auto-permission (Codex) | Codex `-a never -s workspace-write` | #830 ✅ landed — Cursor ✅ landed #829 |
> | MCP | `codex mcp`, `opencode mcp` (Cursor has no `mcp add`; file-based `~/.cursor/mcp.json`) | #830 ✅ / #831 ✅ landed — Cursor ✅ landed #829 (file bridge) — Grok ✅ landed #1205 — Antigravity ✅ landed #1207 — Muse ✅ landed #1209 (file bridge) |
> | Review (Codex) | `codex review --base <branch>` / `codex exec review` | #830 ✅ landed |
> | Hook → session scope | `.codex/hooks.json`, `.opencode/plugins/` (per-worktree UUID) | #830 ✅ / #831 ✅ landed — Cursor ✅ landed #829 |
> | Remote control (Codex) | experimental `codex remote-control` / `--remote` | ✅ **closed [CROW-1001](https://github.com/corveil/crow/issues/1001)** — badge flipped on the `crow send` path; native RC pinned as non-viable |
>
> Codex **async hooks** are no longer absent upstream: they landed in
> `0.148.0` and Crow now emits them behind a version probe
> ([CROW-999](https://github.com/corveil/crow/issues/999)). See the gap audit
> for flags, min versions, and closing approaches.
>
> **[#830](https://github.com/corveil/crow/issues/830) (Codex) landed** — the
> Codex cells above now reflect shipped state: resume on restart (`resume
> --last` then; by id since CROW-1542), bounded
> `-a never -s workspace-write` on interactive `.job` launches, MCP mirror from
> `~/.claude.json`, and
> per-worktree **project-trust** seeding (`CodexTrustSeeder`). Review uses the
> **inlined `/crow-review-pr` skill body** (like Cursor/OpenCode), *not* the
> native `codex review --base` subcommand: `codex review` only prints local
> findings and posts no GitHub verdict, so a review driven by it could never
> satisfy Crow's completion contract (`decideReviewCompletions` needs a posted
> verdict) and would be re-kicked on every head-SHA advance. **Closed by
> [CROW-1060](https://github.com/corveil/crow/issues/1060):** the two
> hook-scope deferrals from #830 landed together — Codex now writes per-worktree
> `.codex/hooks.json` with `--session <uuid>` baked in (the same good tier as
> Cursor/Grok/Muse), the retired global `~/.codex/hooks.json` writer is stripped
> once at daemon boot (`removeManagedGlobalConfig`, so no double-fire during
> migration), and the `notify`→`CodexNotifyCommand` bridge is gone (the
> per-worktree `Stop` hook drives `.done` on its own). The third deferral —
> flipping `supportsRemoteControl` — was **closed by
> [CROW-1001](https://github.com/corveil/crow/issues/1001)**, though not on the
> premise #830 recorded: the flag is `true` because the shared `crow send` paste
> path drives the Codex TUI (verified end-to-end on 0.141.0), *not* because
> native `codex remote-control` was validated. That path is pinned non-viable —
> see the Remote control note below. See the gap audit §3b update.
>
> **[#831](https://github.com/corveil/crow/issues/831) (OpenCode) landed** — the
> OpenCode cells above now reflect shipped state. Hooks moved off the host-global
> plugin: `OpenCodeHookConfigWriter` writes a **per-worktree**
> `<worktree>/.opencode/plugins/crow-hooks.js` with `--session <uuid>` baked in
> (per-session UUID scope, not `cwd`), and the global
> `~/.config/opencode/plugins/crow-hooks.js` installed at boot is a
> self-suppressing fallback — its plugin body returns no hooks whenever a
> per-project `crow-hooks.js` exists, so the two never double-fire. MCP is wired:
> `OpenCodeMCPConfigWriter` mirrors the user's `jira` server from `~/.claude.json`
> into `<configHome>/opencode.json` (`mcp.jira`) at daemon boot from
> `LaunchScaffold`, the file-based analogue of Codex's `config.toml` mirror. The
> remaining OpenCode gaps are unchanged: `.work` still launches bare (a product
> choice, not a missing flag), and native RC stays a `crow send` paste.

## Running without a terminal (the SDK runtime)

Claude Code, Codex and OpenCode (2.6.7 or newer) run on the
[SDK runtime](agent-runtime.md) as well as in a terminal, and so do Grok Build's
work sessions (1.0.122 or newer on 1.x, 2.0.31 or newer) and Antigravity's (1.6.1
or newer). The other two run in a terminal only. Studies in December 2026 asked
what each could run on instead, and
[ADR 0050](adr/0050-terminal-only-agents-verdicts.md) records the verdicts. The
work is epic [#2035](https://github.com/corveil/crow/issues/2035). OpenCode's
runner came with [#2036](https://github.com/corveil/crow/issues/2036), its work
sessions with [#2037](https://github.com/corveil/crow/issues/2037), and its
reviews, jobs and Managers with
[#2039](https://github.com/corveil/crow/issues/2039). Grok Build's client came with
[#2041](https://github.com/corveil/crow/issues/2041) and its work sessions with
[#2042](https://github.com/corveil/crow/issues/2042). Antigravity's work sessions
came with [#2044](https://github.com/corveil/crow/issues/2044), on the same client.
An OpenCode, Grok Build or Antigravity session doesn't switch between the runtimes.

| | OpenCode | Cursor | Grok Build | Antigravity | Muse Code |
|---|---|---|---|---|---|
| **Runs in Crow** | Work sessions, reviews, jobs and Managers, on 2.6.7 or newer ([#2037](https://github.com/corveil/crow/issues/2037), [#2039](https://github.com/corveil/crow/issues/2039)) | No | Work sessions, on 1.0.122 or newer 1.x, and 2.0.31 or newer ([#2042](https://github.com/corveil/crow/issues/2042)) | Work sessions, on 1.6.1 or newer, not in a workspace with a gateway ([#2044](https://github.com/corveil/crow/issues/2044)) | No |
| **Verdict** | Move | Replaced by Grok Build | Move: the probe says go, with limits ([below](#grok-build-over-acp-probed-2026-12-29)) | Move: the probe says go, with limits ([below](#antigravity-over-acp-probed-2026-12-29)) | **No for now:** the probe wasn't run ([below](#muse-code-no-for-now-2026-12-29)) |
| **Through** | Its own server, `opencode serve --stdio` | — (`cursor-agent acp` is the fallback) | ACP v1, `grok agent stdio` | ACP v1, `agy acp` | Its own protocol, `muse serve` |
| **How we know** | Run on 2.6.7 and 2.7.0, with a mock model | ACP run on 2026.10.01; its SDK read | **Run** on 1.0.122 and 2.0.31 | **Run** on 1.6.1 and 1.6.5 | Read, SDK 1.5.5 |
| **Text and tool rows** | Yes | Yes | Yes | Yes | Yes |
| **Fetching a web page** | On 2.6.7, with OpenCode's own `webfetch`, which asks where a command does. Not since 2.7.0, which can only do it in a script, and Crow keeps scripts off ([why](agent-runtime.md#opencode), [#2086](https://github.com/corveil/crow/issues/2086)); a command such as `curl` still can | Not checked | Not checked | Not checked | Not checked |
| **Permission modes** | Plan, default, accept edits. It has no sandbox and no reviewer, so Auto only for jobs or Managers the operator [lets run without asking](agent-runtime.md#opencode-without-asking) | Not checked | Plan and default, on both. Finishing a plan is a card with **Approve** and **Keep planning**. In default, some commands run unasked ([below](#grok-build-over-acp-probed-2026-12-29)) | Default, accept edits and plan. **Plan asks before an edit; it doesn't refuse it.** Auto sandboxes commands, but its file tools wrote outside the project unasked, so Crow doesn't offer Auto ([below](#antigravity-over-acp-probed-2026-12-29)) | Not checked |
| **Sign-in** | Its own, in Crow's database; the user's is never read ([Sign-in](agent-runtime.md#sign-in)) | Not checked | The user's own: 1.x at xAI, 2.x through a cursor.com page. Crow never reads the token ([Sign-in](agent-runtime.md#sign-in)) | Its own: `agy login`, in a terminal. Signed out, a session is refused with ACP's own error. Crow asks `agy login --status` and never reads the token ([Sign-in](agent-runtime.md#sign-in)) | Not checked |
| **A review loads nothing from the clone** | Yes, checked at each start ([OpenCode reviews](agent-runtime.md#opencode-reviews)) | Not checked | An untrusted clone loaded nothing on either version. Not tried as a review | **No:** a clone's `.agents/` hooks and MCP servers ran, with no trust question | Not checked |
| **Approvals from outside** | Yes | Yes over ACP, no over its SDK | Yes | Yes | Yes |
| **A message with a rejection** | Yes | No: ACP has no place for one | No. A rejection ends the turn, and the next message reaches the model right after it | No. A rejection ends the turn, and the next message reaches the model right after it | Not checked |
| **Questions** | Yes | No | Yes, vendor method, even to a client that offers ACP's forms | Yes, as ACP forms | Yes |
| **Crow's brief** | Yes, a session instruction entry | Not checked | Yes, in the vendor field `_meta.rules`, on a new session and each resume. ACP's `systemPrompt` is not advertised, and a text block did not work | Yes, in the vendor field `_meta.antigravity.systemPrompt`, on a new session and each resume. It outlives a compaction, which the client can't see. ACP's own `systemPrompt` is not advertised. A text block worked too | Yes, `developerPrompt`; it replaces the user's own |
| **Steer / queue** | Both; Crow holds the queue | Neither: a second prompt cancels the turn | Both. Steering is a vendor method, and turns off if a version lacks it; Crow holds the queue | Both. A steer is a second prompt, which joins the running turn; Crow holds the queue | Both |
| **Interrupt, resume by id, model choice** | Yes | Yes | Yes, also after a kill and after an update from 1.x to 2.x | Yes, also after a kill. A resume forgets the mode, model and effort, so Crow sends them again | Yes |
| **Usage** | Yes | No over ACP | Yes, per turn; none for a turn cut before a model call finished | Yes, per turn, without subagents; none for a failed turn or one `agy` starts by itself | Yes |
| **Subagents** | Yes | Partly | Yes: the subagent's own rows arrive, under its own session id. 2.x links them to the tool call from the start, 1.x only at the end ([below](#grok-build-over-acp-probed-2026-12-29)) | Partly: only a subagent's tool calls that needed approval arrive | Yes |
| **Workspace gateway** | Yes, through a relay in the runner: OpenCode never holds the key | No | Yes, through a relay in the runner, since a command can read a key Grok holds. Refused when a Grok config of the user's names an address of its own | **No: refused, with the reason.** It would need a relay in the runner that speaks Gemini's format, since a command can read a key `agy` holds | Not settled: probably with an API key, but Meta's terms may ask for its written permission ([below](#muse-code-no-for-now-2026-12-29)) |
| **Log upload** | Yes, from Crow's database ([OpenCode's databases](session-log-collector.md#opencodes-databases)) | With a small change | 1.x yes. 2.x **no**: it saves sessions in SQLite, elsewhere | Yes: the runner's conversation id is recorded, as hooks do for a terminal. Not a subagent's own transcript | Yes |
| **Study** | [#1990](https://github.com/corveil/crow/issues/1990) | [#1991](https://github.com/corveil/crow/issues/1991) | [#1992](https://github.com/corveil/crow/issues/1992), probe [#2040](https://github.com/corveil/crow/issues/2040) | [#1993](https://github.com/corveil/crow/issues/1993), probe [#2043](https://github.com/corveil/crow/issues/2043) | [#1994](https://github.com/corveil/crow/issues/1994) |

For Muse Code, a "yes" here comes from the vendor's docs or source. Nobody has
run it for Crow this way, and its probe was called off. A later probe would
replace the column with what it saw, as Grok Build's and Antigravity's did.

### Grok Build on the SDK runtime

What a Grok Build work session does and doesn't do is in
[SDK runtime: Grok Build](agent-runtime.md#grok-build). How it is built:

- **A profile over the shared ACP client** (`grok-profile.mjs`): the launch, the two modes, and every request of Grok's own. The client names no agent.
- **What the runner asks Grok for beyond ACP** is `_x.ai/interject` (steering) and nothing else. It answers `_x.ai/exit_plan_mode`, `_x.ai/ask_user_question` and `_x.ai/mcp/elicit`. A test fails if another `x.ai` request is ever sent, `x.ai/auth/getBearerToken` and `x.ai/getApiKey` above all.
- **A missing or changed method** turns its control off and leaves a notice. An unknown request from Grok gets "Method not found", never silence.
- **Run through the runner's own code on 1.0.122 and 2.0.31, with a scripted model (2026-12-29):** `grok-live.test.mjs`, which can be run again on a new release.
  - **A finished plan:** approving it leaves plan mode. "Keep planning" stays in it and the model gets the words. Stop ends the turn. 2.x sends the same request as 1.x, with a YAML header before the plan, which Crow takes off the card.
  - **"Always approve" in the user's config** made both run a command unasked. With `yoloMode: false` and `autoMode: false` in `_meta`, both asked.
  - **An image in a steer, an MCP server's form, a resume and a change of effort** worked on both.
  - **Behind the gateway,** no request went past the relay. That took more than the flag: 1.0.122 asked `api.x.ai` once until `GROK_XAI_API_BASE_URL` was set as well, 2.0.31 asks for a model by the relay's id and not its name, and a signed-in 1.0.122 sends its sign-in, not the token, to a model's address. With a proxy set and no `NO_PROXY`, both sent requests for the relay to the proxy, and 1.0.122 couldn't start, until the runner exempted the relay's address.
  - **Not run:** a real gateway, and 2.x signed in through this code (the probe below ran 2.x signed in on a relay).
- **Run by hand through the same code on 1.0.122, with a real model (2026-12-29):** `grok-4.7`, signed in, no gateway. Crow's own brief was followed in 27 of 27 questions, 9 each before `/compact`, after it, and after a resume. Without the brief, 0 of 18 ([counts and method](https://github.com/corveil/crow/issues/2042#issuecomment-8208386690)). A compaction that Grok starts by itself wasn't tried.
- **The gateway's models** reach Grok under ids of Crow's own (`crow-corveil/<model>`), each with an address and a token of the relay's. Grok may save that list, token included, in `~/.grok/models_cache.json`. The token is dead once the session's relay closes.

### Antigravity on the SDK runtime

What an Antigravity work session does and doesn't do is in
[SDK runtime: Antigravity](agent-runtime.md#antigravity). How it is built:

- **A profile over the shared ACP client** (`antigravity-profile.mjs`), with no request of its own. The client still names no agent. What it had to learn is off unless a profile turns it on, so Grok Build's behaviour and recordings didn't change:
  - **`promptsJoin`:** a steer is another `session/prompt`. The turn ends with the answer to the last one open.
  - **`turnEnd`:** what the answer and the last message say about how a turn went. That is how a failed turn, and one that a rejection ended, are told from a finished one.
  - **`startsTurns`:** rows that arrive with no turn open get one. It ends after 30 seconds of quiet with nothing running or waiting, and the notice `turn_end_unknown` says that this is a guess. A message sent meanwhile goes into it, and the answer to that message ends it. The mode, model and effort the operator chose since go first, as before any turn: `agy` may be done already, and the message's work must not run in the old mode. How `agy` takes a message, or a `session/set_mode`, then hasn't been seen. The `Stop` hook could say more, but Crow puts no hooks in an SDK session.
  - **`leftRunning`:** a call with `IsDaemon: true` (a daemon, and a cron `schedule`) isn't closed with its turn. A notice names it, and it is a task until `agy` sends its end or the process is gone, so Crow doesn't park or stop the runner under it. A command is a `shell` task, a schedule a `monitor`.
  - **`oneProcess`:** the runner writes the pid and start time of its `agy` to a file before it opens the conversation. The next runner waits for that process, 7 seconds at most, and refuses the start if it is still there.
  - **`ownWordsField`:** the "Other" beside a question is the question's own-words answer.
- **How it was checked:** every recording of 1.6.1 and 1.6.5 is played through the profile in `antigravity-profile.test.mjs`, and both versions give the same rows, turns and requests. The rest runs against a scripted ACP agent.
- **Not run:** this code against a real `agy`, and a session in an installed Crow. The recordings leave open how `agy` takes a steer while an approval is open or during a turn it started itself, `session/cancel` during such a turn, whether a cancel ends a daemon and whether its end is sent then, whether a schedule that repeats is reported as ended at its first run (the recorded one ran once, `MaxIterations: 1`; if it is, Crow can park the runner before the next run), and an error after the turn's first model call. They also leave open what happens when `agy` is killed during a running command and the conversation is resumed: [a report on 1.5.2](https://discuss.ai.google.dev/t/bug-antigravity-acp-1-5-2-session-never-ends-a-turn-no-session-prompt-response-session-cancel-ignored-after-a-background-command-is-interrupted-by-an-agent-restart/204906) says that such a session never ends a turn again and ignores a cancel.

### Grok Build over ACP, probed 2026-12-29

**Go, with named limits** ([#2040](https://github.com/corveil/crow/issues/2040)). `grok agent stdio` was run on **1.0.122** and **2.0.31**, the newest of each that day. Both answer ACP version 1 and were built from the same commit (`6601fc1d2a9d`). Those two are the version floor: 1.0.122 for 1.x, and 2.0.31 for 2.x.

**How it was run.** Each version had its own `HOME`, and most checks used a scripted model on loopback, signed out. 2.0.31 was also run signed in, with `grok-4.7`. 1.0.122 wasn't run signed in during this probe: its device sign-in never completed, though the operator approved the code twice. The browser sign-in, `grok login --oauth`, worked later that day, and a real model on 1.x was then [checked for the brief only](#grok-build-on-the-sdk-runtime). The recordings are in [`fixtures/grok/`](../Packages/CrowDaemon/agent-runtime/fixtures/grok/README.md).

| Check | 1.0.122 | 2.0.31 |
|---|---|---|
| Turn with an approval, a question, a steer and an interrupt | Yes | Yes |
| Resume by id after SIGKILL mid-turn | Yes. The cut answer's text is gone | Yes. The cut answer's text is kept |
| Resume in 2.x of a session made in 1.x | — | Yes, but `_meta.rules` is lost unless it is sent again |
| `sessionCapabilities.systemPrompt` | Not advertised | Not advertised |
| Compaction visible to the client | `/compact`: `auto_compact_completed`. An automatic one: `auto_compact_started`, then `auto_compact_failed` in the one tried, because the scripted summary was too short | `auto_compact_started`, then `auto_compact_completed`, for both |
| Crow's log sync finds the transcript | Yes | **No** |
| A command or subagent can read a key Grok holds | **Yes**, in its own environment | **Yes**, with `ps -E` on a parent process |
| Untrusted clone: hooks, MCP servers, instructions, skills, permission rules | None loaded | None loaded |
| Finishing a plan (`exit_plan_mode`) | Sent to the client as a request. Refusing it cancelled the turn. Each answer was [run later](#grok-build-on-the-sdk-runtime) | [Run later](#grok-build-on-the-sdk-runtime): the same request |
| A subagent's rows reach the client | Yes. Linked to the tool call when it ends | Yes. Linked to the tool call from the first row |
| Two sessions at once on one Grok home | Yes | Yes |
| The same session opened by two processes | Allowed, and the two histories split | Refused: `held_by_other_process` |
| Images | Yes | Yes |
| An old Cursor chat resumes | No | Yes, by id and only in its own folder. `session/list` doesn't show it |

**What the runner has to do about it:**

- **The brief goes in `_meta.rules`** on `session/new`, and again on each resume. This is Grok's own field, which adds to its system prompt. With the real model on 2.0.31, a test instruction sent that way was followed in 18 of 18 replies, across a compaction and a resume. On 1.0.122 a real model [followed Crow's own brief](#grok-build-on-the-sdk-runtime) through both as well. Sent as a text block, on 2.0.31, the test instruction was followed in 0 of 18, even before the compaction. Grok joins that block to the operator's text in one message, and a compaction drops it. The rules are fixed when a session is created: a different text on a later resume is ignored, except on the first resume in 2.x of a 1.x session.
- **A gateway needs a relay in the runner,** as OpenCode has, so that Grok holds only a loopback token. `grok agent --xai-api-base-url <relay> stdio` with the token in `XAI_API_KEY` works on both versions and changes no file. 2.0.31 stayed on the relay while signed in as well; 1.0.122 was only tried signed out (crow#2042 [ran it signed in](#grok-build-on-the-sdk-runtime), and it needed more). The relay's `/v1/models` must give each model's `apiBackend`, or 2.x uses the Responses API. Grok's own filter, `[shell_environment_policy]`, isn't enough: it doesn't stop `ps -E` on 1.x, and `grok agent stdio` on 2.x refuses to start with it set.
- **A model in the user's own config can go around that relay.** A `[model.<name>]` entry keeps its own address and key, and can be the default. The runner has to choose the relay's model by id and refuse the start if an entry of the user's claims that id. 1.x also sends side requests, such as titles, for `grok-4.6` to the relay.
- **Rejecting ends the turn:** `stopReason: "cancelled"` with `cancellationCategory: "PermissionRejected"`. The model isn't called again. A message sent next follows the rejection in the history, and the real model took it as the reason.
- **Default mode doesn't ask about everything.** `ls`, `cat`, `mkdir` and `touch` ran unasked, also `touch` on a file outside the project. `rm`, a redirect, `git commit`, `curl`, `python3`, `node` and `env` asked. Starting a subagent asks too.
- **Modes:** `session/set_mode` takes `default`, `plan` and `ask`. 2.x lists those three as `availableModes` when a session is created, loaded or resumed. **1.x never lists any,** so the profile has to supply them.
  - **Accept edits** is a start flag, `--permission-mode acceptEdits`, and only on 2.x (1.x refuses the start). 2.x then still reports its mode as `default`. On both versions, an edit's approval also offers `allow-edits-session`, and after that answer the next edit in the session doesn't ask.
  - **Plan mode refuses edits but not commands.** `python3` and `rm` asked, and ran once approved.
  - **`--permission-mode dontAsk` still asked,** on both.
- **A subagent has a session of its own.** `subagent_spawned` comes under the parent's `sessionId` and gives the new one as `child_session_id`. The subagent's prompt, tool calls and answer are then `session/update` frames under that id. `subagent_finished` comes under the parent's again. Neither notice names the parent's tool call.
  - **The link on 2.x:** the subagent's first update, its prompt, carries the parent's tool call id in `_meta.taskCallId`.
  - **The link on both,** once the subagent is done: the parent's finished `spawn_subagent` call has the child's id in `rawOutput.subagent_id`. On 1.x nothing recorded gives it sooner.
  - **Its approvals come under the parent's `sessionId`.** Only `_meta["x.ai/requestingSessionId"]` on the request says which session asked.
  - **On 1.x a subagent also sends its own `turn_completed`,** under its own id. That isn't the end of the operator's turn.
- **Finishing a plan is a request of its own, and the client has to answer it.** When the agent calls `exit_plan_mode`, Grok sends the client `_x.ai/exit_plan_mode` with `sessionId`, `toolCallId` and `planContent` (null when no plan was written), and waits. It doesn't come as `session/request_permission`. On 1.0.122 the probe answered "Method not found": the tool call failed with "Plan approval could not be completed because the client disconnected", and the turn ended `cancelled` with `PermissionCancelled`. So a runner that offers plan mode without this handler can't finish a plan.
  - **The answer, read in the public source** (`approved` and `cancelled` were [run later](#grok-build-on-the-sdk-runtime))**:** `{"outcome": "approved" | "cancelled" | "abandoned", "feedback": "…"}`. `approved` leaves plan mode and the agent goes on. `cancelled` stays in plan mode, and the model gets `feedback` if a plan was written. `abandoned` leaves plan mode without approval. Any other outcome counts as `cancelled`.
  - **After an error or a disconnect,** the source keeps the approval open and sends the request again when the session is loaded, if a plan was written.
- **An MCP server's question is another such request,** `_x.ai/mcp/elicit`, answered with an `outcome` of `accept` (with `content`), `decline` or `cancel`. This was read in the same source; no MCP server asked anything in the probe. crow#2042 ran `accept`.
- **"Always allow" for a command outlives the session.** It is saved for that folder in `permission.toml` and applies to later sessions there. The button says "don't ask again for bash commands", but what was saved was the one exact command.
- **Questions time out.** The model is then told the operator declined to answer. The default is 30 minutes in the public source (not waited for). `GROK_ASK_USER_QUESTION_TIMEOUT_SECS` changes it, and a year was accepted. An approval was still waiting after 15 seconds with that set to 5.
- **Transcripts on 2.x** are in `<grok home>/agent-host/sessions/<id>/session.sqlite`. On 1.x, `chat_history.jsonl` is rewritten: a compaction removes the earlier turns and old tool results are blanked. `updates.jsonl` beside it keeps the turns.
- **Token counts are in `_meta.usage`** of each turn's result, subagents included. Don't use the counts beside it: on 1.x they cover only the last model call, and on 2.x they leave out subagents. A turn cut before any model call finished has none.
- **Failures:** 401, 403 and 400 fail the prompt at once with `http_status` in the error. A 429 is `-32003`, after one retry in the test. A 500 and an empty answer are retried. `_x.ai/session_notification` reports each retry of a 429 or a 500 as `retry_state`; for an empty answer only 1.x does. A damaged image is dropped with an `image_dropped` notice, and the turn goes on without it.
- **2.x starts a background service for each client,** which took about 5 seconds, and over a minute on a busy Mac. It stopped with its client each time, also after SIGKILL. It leaves empty lock files in `$TMPDIR/grok-<uid>/`.
- **2.x signs in through a cursor.com page,** and 1.x at accounts.x.ai.
- **On the wire the vendor methods start with an underscore:** `_x.ai/interject`, `_x.ai/ask_user_question`, `_x.ai/exit_plan_mode`.
- **A refused question comes back under another name on 2.x.** When the client answers `_x.ai/ask_user_question` with "Method not found", 2.0.31 sends the same question as `cursor/ask_question`. With that refused too, the tool call fails and the turn goes on. 1.0.122 goes straight to the failed tool call. The shared client has to answer requests it doesn't know with an error, not leave them waiting.
- **Don't advertise `x.ai/folderTrust.interactive`** unless the runner handles it. In the public source, only a client that does is asked to trust a folder. The probe didn't, and wasn't asked.

**Not checked in this probe** (crow#2042 did the first two): finishing a plan on 2.x, or with any answer but a refusal on 1.x; a question from an MCP server; a real gateway (the relay was a stand-in); a rollout that moves an install to 2.x by itself (`grok update` was run by hand); and hooks in the user's own `~/.claude`, `~/.cursor` or `~/.grok`, which were empty here.

**Seen but not recorded:** the signed-in runs on 2.0.31 (with the 18-of-18 and 0-of-18 counts), the `ps -E` read, the untrusted clone, most of the list of commands that ask, the mode start flags, commands in plan mode, an automatic compaction, "always allow" in a later session, two different sessions at once, sending the rules again on a resume, log sync, and the Cursor chat.

### Antigravity over ACP, probed 2026-12-29

**Go, with named limits** ([#2043](https://github.com/corveil/crow/issues/2043)). `agy acp` was run on **1.6.5**, the newest that day, and on **1.6.1**. Both answer ACP version 1. **The version floor is 1.6.1,** the oldest one tried. ACP itself is in `agy` from 1.5.0.

**How it was run.** Each version had its own `HOME`, and most checks used a scripted model on loopback, signed out. Some were run again signed in on Google's free plan, with a real Gemini model. The recordings are in [`fixtures/antigravity/`](../Packages/CrowDaemon/agent-runtime/fixtures/antigravity/README.md). Every row holds for both versions unless it says otherwise.

| Check | 1.6.1 and 1.6.5 |
|---|---|
| Turn with an approval, a question, a steer and a cancel | Yes |
| Resume by id after SIGKILL mid-turn | Yes. The cut answer's text is gone for the model. `session/load` still shows it |
| `session/load` | Replays messages, answers, and tool calls with their output, before it answers. The replay has no times |
| `sessionCapabilities.systemPrompt` | Not advertised. A vendor field does the same |
| Compaction visible to the client | **No,** neither `/compact` nor an automatic one. After an automatic one, the `used` count of `usage_update` is lower |
| Crow's log sync finds the transcript | Yes, once it knows the conversation id (1.6.5) |
| A command can read a key `agy` holds | **Yes,** in its own environment and with `ps -E` on `agy` |
| Untrusted clone | **Its `.agents/` hooks and MCP servers ran, and its `AGENTS.md` was read.** Over ACP nothing asks whether to trust the folder |
| A subagent's rows reach the client | Only tool calls that needed an approval |
| A turn `agy` starts by itself | Its rows arrive. **Its end doesn't** |
| Two sessions at once on one home | Yes |
| The same conversation opened by two processes | Allowed, also a terminal beside ACP (1.6.5), and the histories split |
| Images | The client can send one. A real model wasn't tried |

**What the runner has to do about it:**

- **The brief goes in `_meta: {antigravity: {systemPrompt: {append: "…"}}}`** on `session/new`. It joins the system prompt, and stays there after a compaction and after a resume, even one that doesn't send it again. A different text on a resume counts only for that process. ACP's own `systemPrompt` was ignored without an error (1.6.5). With a real model, a test instruction was followed in 24 of 24 replies sent this way (18 on 1.6.5, 6 on 1.6.1), across a compaction and a resume. As a text block it was also 24 of 24. The field is still the better choice: the client can't see a compaction, so it would never know when to send a block again.
- **Rejecting ends the turn, with `stopReason: "end_turn"`,** not `cancelled`. The model isn't called again. A message sent next follows the rejection in the history, and the real model took it as the reason, both times it was tried. Rejecting a subagent's call ends the operator's turn too.
- **No approval offered "always allow",** only `allow` and `deny`. Rules saved in the user's own `settings.json` (`permissions.allow`, `permissions.deny`) do apply.
- **Modes** are set with `session/set_mode` or the `mode` option:
  - **`default`** asked for each of the 18 commands tried, `ls` and `pwd` included. It also asked for each edit tried, and for reads outside the project, but not for reads inside it.
  - **`accept-edits`** asks for the same, except edits inside the project. `.git` still asks.
  - **`plan` doesn't refuse edits or commands. It asks,** and an approved one runs. The mode is an instruction to the model.
  - **`auto`** isn't offered with an API key. It is on a signed-in account and through a gateway. Commands run unasked in a sandbox, which blocked the network and the outside files that were tried, but not `/tmp`. A command that wants out of the sandbox goes to a model for review, and then to the operator. **The file tools aren't sandboxed:** a write and a read outside the project ran unasked. So `auto` needs `run_without_asking`, as on OpenCode. (Run on 1.6.5.)
- **Finishing a plan needs no vendor request.** The agent writes `implementation_plan.md` in its own folder, unasked, and ends the turn. The operator's next message approves it or not. The session stays in plan mode, so the edits that follow ask, unless Crow changes the mode.
- **A resume in a new process starts with the default model, effort and mode.** Send the operator's choices again before the next turn. The shared client does.
- **Stop `agy` before killing it.** Closing its stdin, or SIGTERM, ended it and its running command within 50 ms. **After SIGKILL the command went on** and finished its work.
- **One process per conversation.** `agy` has no lock. With two, each kept its own history, and one side's messages were gone from what was saved.
- **A gateway needs a relay in the runner,** as OpenCode has, so that `agy` holds only a loopback token. `AGY_LLM_GATEWAY_URL` took an `http://127.0.0.1` address, needs no sign-in, and sends the token as `Authorization: Bearer`. The relay has to serve Gemini's format, with `/v1beta/models` and `/v1/models`. Commands in Auto's sandbox could read the key as well.
- **Transcripts** are in `~/.gemini/antigravity-cli/brain/<session id>/.system_generated/logs/transcript_full.jsonl`. The ACP session id is the conversation id. Crow learns it from hooks today, so a runner has to record it itself.
- **Signed out, `session/new` is refused** with ACP's `auth_required` (`-32000`), which the shared client already turns into the profile's `signInHelp`. `agy login --status` answers without a session: exit 0 signed in, 1 signed out. `agy login` opens a browser and then asks in the terminal which plan to use, so it needs one.
- **Token counts are in the prompt's answer,** as `usage`. `inputTokens` leaves out the cached ones, so add `cachedReadTokens` for Crow's total. `outputTokens` includes the thinking. A subagent's tokens aren't in it.
- **Reviews stay off.** `agy` itself keeps nothing of a clone out, so a review needs its own work and proof first (ADR 0050, decision 4).
- **Set `AGY_CLI_DISABLE_AUTO_UPDATE=true`,** or `agy` can replace itself.

**What the shared ACP client couldn't do for it.** These recordings were also played through [the client](../Packages/CrowDaemon/agent-runtime/README.md#the-shared-acp-client-crow2041) as it was before [#2044](https://github.com/corveil/crow/issues/2044), with a trial profile. Turns, approvals, rejections, cancels, resume, the brief and earlier turns came out right with profile fields alone. These didn't, and [#2044](#antigravity-on-the-sdk-runtime) changed the client for them:

- **A steer ran twice.** For `agy` a steer is a second `session/prompt`. It answers the first one with `end_turn` within about 20 ms, and the work goes on under the second. The client took that answer as the turn's end, closed the running command's row as interrupted, and after 2 seconds sent the steer again as a new turn.
- **A failed turn looked finished.** An error from the model (400, 401, 403 and 500 were tried) arrives as an ordinary message that starts with `⚠ agent executor error:`, with `end_turn` and no `usage`. A 500 isn't retried. **A 429 is retried in silence:** after 90 seconds and 7 requests, the client had been told nothing about it. That one is still so.
- **A turn `agy` starts by itself had no turn to go in.** A background command or a one-shot timer keeps the prompt open, so those are fine. A daemon that ends, and a cron schedule, start one after the prompt was answered. Its text, tool calls and approvals arrive, with nothing to say that it's over. The `Stop` hook does say so, with `fullyIdle: true`. It comes with `fullyIdle: false` while background work is left, and not at all after a rejection or a cancel.
- **A question showed as a form.** `agy` adds an optional "Other" field to each question.
- **A subagent's rows looked like the main agent's.** They come under the main session's id. What marks them is the tool call id, `<subagent's conversation id>:<call id>`. The `invoke_subagent` call is finished at once and doesn't name the subagent. Its text, its reads and its answer never arrive. The prompt stays open until it is done.

**Not checked:** a real gateway (it was a stand-in), its `openai` format (`agy` asks at `/v1/chat/completions`, and the stand-in didn't answer), an HTTP MCP server from the client (a stdio one works), `agy acp --process-per-session`, a paid plan, a real quota limit, an image with a real model, and the brief on `session/load`.

**Seen but not recorded:** the signed-in runs, with the counts for the brief; the list of what asks in each mode; Auto; saved rules; the hooks; what `agy` leaves running when it is stopped; the terminal beside ACP; log sync; the untrusted clone; changing the model and effort; images and MCP servers; and the signed-out refusal.

### Muse Code: no for now, 2026-12-29

**No, by the operator's decision** ([#2045](https://github.com/corveil/crow/issues/2045)). The probe wasn't run, so its runner ([#2046](https://github.com/corveil/crow/issues/2046)) doesn't start. Muse Code keeps its terminal adapter as it is. This says nothing against `muse serve`: on paper it covers nearly all of what Crow needs ([#1994](https://github.com/corveil/crow/issues/1994)).

**Why:**

- **It couldn't be run.** Muse's installer and Meta's models are on `meta.ai`, which policy blocks on the Mac the probe was to run on. Nothing was installed or signed in to.
- **Meta hasn't said that another app may drive Muse on a person's own subscription.** The question is [meta-models/muse-code-sdk#167](https://github.com/meta-models/muse-code-sdk/issues/167), open since 2026-12-16 with no reply on 2026-12-29. A [similar one](https://github.com/meta-models/muse-code-sdk/issues/8) from September got an answer on cancelling turns only.

**What Meta's pages say.** These are excerpts from a web search on 2026-12-29. The pages themselves weren't opened, so read them in full before relying on this.

| Page | Excerpt | What it could mean for Crow |
|---|---|---|
| [Model API terms](https://dev.meta.ai/legal/terms-of-service), section 3.2 | A subscription's credential "may not be used to access the Services outside the coding harness" | Crow would start Meta's own `muse serve`, which may count as inside the harness. Meta hasn't said |
| [Subscriptions](https://dev.meta.ai/docs/muse-code/subscriptions) | A plan "works only through the Muse Code CLI while signed in with your Meta Model API account" | The same question |
| The same terms, on third parties | Access through a "model aggregator, API gateway, proxy, or similar offering" needs Meta's written authorization | A Corveil gateway for Muse may need it, also with an API key |

**Not checked,** all of it from #2045's list: the permission profiles and `auto`, an approval, a question's countdown, a steer, an interrupt, `developerPrompt` across a compaction and a resume, a message with a rejection, a resume after a kill, a gateway and whether commands see its key, the transcript's path and `workspace_root`, and the SDK on Node 18.14 (its `package.json` asks for 20 or newer). **There is no version floor:** #1994's suggestion of 1.5.0 was never run.

**What would reopen it:** someone wants Muse in Crow, and a machine where policy allows `meta.ai`. The operator said how the probe should sign in if it does run: a throwaway home folder, a fake key with a scripted local model for most checks, and a pay-as-you-go API key for the few that need a real model. That leaves the subscription question open, so a runner that uses a person's subscription still needs Meta's answer, or the operator's decision to go on without it.

## Notes per dimension

Each note cites the source of truth. Line numbers drift; the symbol names are
stable anchors.

### Binary token & registration

Each harness declares a `launchCommandToken` — the binary name Crow resolves on
`PATH` and the token the `send` RPC watches for to decide whether a
managed-terminal command needs hook/env prep.

- Tokens: `claude`, `cursor-agent`, `codex`, `opencode`, `grok`, `agy`, `muse`
  (`ClaudeCodeAgent`, `CursorAgent`, `OpenAICodexAgent`, `OpenCodeAgent`,
  `GrokAgent`, `AntigravityAgent`, `MuseAgent`).
- **Cursor ships two names for one executable**, and Crow prefers the
  unambiguous `cursor-agent`; the generic `agent` is kept as an
  `alternateLaunchCommandTokens` alias for older installs. The generic name
  genuinely collides: CI runners (Azure DevOps, TeamCity) ship an `agent`, and —
  observed in the field — **xAI's grok-build installs `~/.grok/bin/agent`**
  (mirrored into `~/.local/bin/agent`). On a box with grok-build ahead of Cursor
  on PATH, `agent` resolved to grok-build, so Crow built a Cursor command and ran
  Grok's binary, which died on the first flag it lacks
  (`error: unexpected argument '--force' found`) — CROW-989, the risk CROW-484
  accepted actually firing. Five defenses now:
  - **Preferred-name-first PATH walk.** `resolveBinary()` is *token-major*: every
    PATH entry is searched for `cursor-agent` before any is searched for `agent`
    (`BinaryTokenResolver.firstOnPath`), so resolution depends on the name rather
    than on install order. Reordering PATH cannot change the selection.
  - **Identity probe** on a bare `agent` match, the CROW-911 seam Grok already
    used. `cursor-agent --help` is matched against `CursorAgent.identityMarkers`
    (`--approve-mcps`, `--trust`, `CURSOR_API_KEY`, `CURSOR_API_ENDPOINT` — the
    flags this adapter actually passes, so the probe answers exactly the question
    the launch depends on). A grok-build `agent` carries none of them and is
    reported unavailable, naming the resolved path, instead of launching and
    failing on flag parsing. `defaults.binaries.cursor` still pins and bypasses
    the probe.
  - **Multi-candidate walk** (CROW-1058, closing the residual CROW-989 left
    open). Discovery no longer judges a token by its first sample:
    `resolveBinaryCandidates()` returns **every** PATH hit across
    `binaryTokens` (still token-major) plus every executable
    `fallbackCandidates` entry, and `AgentDiscovery.evaluate` probes down that
    list until one verifies. A machine whose *only* `cursor-agent` sits behind
    grok-build's `agent` on PATH now registers Cursor instead of greying it out.
    Cost is unchanged for a healthy install — the preferred name is sampled
    first, so the loop exits after one spawn.
  - **Verified-path pin at launch** (CROW-1058). Registration records the path
    that passed the probe in `VerifiedBinaries`, and every launch path reads
    `launchBinary()` rather than `findBinary()`. This is the half of the field
    report that discovery alone could not explain: `findBinary()` re-walked PATH
    on *every* launch and could return a different `agent` than the one boot had
    identified, so a session configured as Cursor exec'd grok-build even with
    `cursor-agent` installed and the boot probe passing. `launchBinary()` is
    pin → verified path → (for an agent that declares an alias) the unambiguous
    preferred name only — so no Cursor launch text can name a `…/bin/agent`
    under any resolution outcome. Its last-resort fallback is the bare
    `cursor-agent` token, which cannot be grok-build: worst case is an honest
    `command not found`, never the wrong agent. Alias-free agents (every other
    harness) are unaffected by the narrowing but still get the pin, which matters
    now that discovery may probe past a first candidate.
  - **Grok channel switch detection** (CROW-1571). Cursor's CLI can now switch
    *itself* to Grok Build 2.0: `cursor-agent update --channel grok`, or a
    background switch Cursor runs on its own when a server-side gate opens
    (signed in, not headless, at most 3 attempts 24 h apart). The switch repoints
    `~/.local/bin/agent`, `grok` and usually `cursor-agent` at
    `$GROK_HOME/bin/agent-host`, so the unambiguous token can exec Grok too.
    Live `agent-host 2.0.7 --help` lists Grok's flags and none of Cursor's
    markers, so the CROW-989 probe already rejected it. But the rejection gave
    the generic "pin the real path" advice, and pinning the switched binary
    skips the probe and launches Grok with `--approve-mcps`, which it lacks.
    `CursorAgent.identityVerdict` lets any Grok signal win: a symlink that
    resolves to `agent-host…` (no spawn), a Grok-only flag in `--help`
    (`--prompt-file`, `--prompt-json`, `--permission-mode`, `--always-approve`,
    the `GrokAgent` markers), or, when `--help` looks like Cursor, a
    `--version` line starting with `grok` (case-insensitive). The `--version`
    check is a backstop for a help text that shares Cursor's markers: the
    binary carries `--trust` / `CURSOR_API_KEY` as strings, though 2.0.7's
    top-level help doesn't print them. Cursor is then
    shown disabled and the boot log names the switch-back command
    (`cursor-agent update --channel cursor`). Crow does **not** map Cursor's
    Run Everything or `chatId` resume onto Grok flags. A switched install can
    still surface as **Grok Build** through the `grok` link the switch creates,
    under `GrokAgent`'s own probe and flags (whether those flags drive a 2.0
    host is a live check, below). A legacy install now costs two spawns (`--help` + `--version`);
    a failed or timed-out `--help` is rejected exactly as before, and a failed
    `--version` keeps the `--help` verdict.
- **Grok's token is `grok`, which collides** with the community
  `superagent-ai/grok-cli` (also installs `grok`). Registration **identity-probes**
  a bare PATH/fallback match — `grok --help` (then `--version`), matched against
  grok-build-specific flag markers in `GrokAgent.identityMarkers` — and shows
  Grok Build **disabled** when the resolved binary is the foreign `grok-cli`
  (`GrokAgent.verifyBinaryIdentity`, CROW-911). The decision is the pure
  `AgentDiscovery.evaluate` (resolve → probe a non-override match), which
  `CrowDaemon.registerAgents` wraps with registry writes + logging. An explicit
  `defaults.binaries.grok` pin is authoritative and **skips the probe**;
  `BinaryOverrides` keys on `AgentKind.rawValue` = `"grok"`. Cursor and Grok share
  one implementation of the bounded subprocess race (`BinaryIdentityProbe`,
  CROW-989) rather than each carrying a copy.
- **Muse's token is `muse`, which collides** with the Muse Sequencer
  (`muse-sequencer.github.io`) and any other same-named tool. Registration
  **identity-probes** a bare PATH/fallback match — `muse --help` (then
  `--version`), matched against Muse Code flag markers in
  `MuseAgent.identityMarkers` (`--disable-approval`, `--trust-workspace`,
  `--sandbox-network`, `--prompt-file`) — and shows Muse Code **disabled** when
  the resolved binary is a foreign `muse`. An explicit `defaults.binaries.muse`
  pin is authoritative and **skips the probe**. Crow never downloads `muse`
  itself: the official installer (`curl -fsSL https://dev.meta.ai/install.sh`)
  writes `~/.local/bin/muse`; Crow only resolves what that installer placed.
  ⚠️ **Trust-boundary delta:** `crowd` now *executes* the PATH-resolved binary
  (an unvetted third-party one) at boot to probe it — inherent to identity
  probing, on the user's own PATH, output only substring-matched (never logged
  or evaluated); the probe is hard-bounded so a hanging binary can't stall boot
  (`BinaryIdentityProbe.run`).
- **Registration order = default.** `AgentRegistry.register` sets the default to
  the *first* kind registered
  ([`AgentRegistry.swift`](../Packages/CrowCore/Sources/CrowCore/Agent/AgentRegistry.swift)).
  `CrowDaemon.registerAgents` registers **Claude unconditionally first** (and
  available), then Codex / Cursor / OpenCode / Antigravity / Grok / Muse as *known* regardless
  of `PATH`, marking each **available** only if `findBinary()` resolves
  ([`CrowDaemon.swift`](../Packages/CrowDaemon/Sources/CrowDaemon/CrowDaemon.swift),
  `registerAgents`; #879). Available agents enter the launchable map; a harness
  whose binary is off `PATH` is **shown disabled in the picker** (greyed-out with
  a "not found on `PATH`" tooltip) and kept out of the launchable map, so a
  handoff to it still throws `agentNotRegistered` — surfaced-but-not-launchable,
  see [ADR 0015](adr/0015-harness-capability-tiers.md). Antigravity's `agy` gate is
  also the safe default while its supply-chain provenance is confirmed (Crow
  never installs `agy`; it only resolves what the official installer placed).
- `findBinary()` resolves in three tiers: explicit `defaults.binaries.<kind>`
  override → `PATH` walk → hardcoded `fallbackCandidates`
  (`CodingAgent` default impl; `BinaryOverrides`, CROW-484).
- **Registration order ≠ new-session default.** First-registered only sets the
  *registry's* fallback (`AgentRegistry.defaultAgent`). The harness a new session
  launches with is config-driven: `AppState.agentKind(for:) =
  agentsByKind[sessionKind.rawValue] ?? defaultAgentKind`, both user-settable in
  Settings → "Default agent" + per-session-kind overrides (CROW-421 / CROW-433).
  `defaultAgentKind` ships as `.claudeCode`, so Claude is the *out-of-the-box*
  default; set it to Cursor and every new session uses Cursor.

### Resume / continue

- **A primary Manager moved to the development root** (crow#1348). A primary
  saved outside the root is moved there on the next surface rebuild. It keeps
  its conversation only when its harness resumes an id from **any** folder
  (`CodingAgent.resumesConversationFromAnyFolder`). Today that is Claude Code
  alone: 2.1.223+ searches every project, and the resumed conversation keeps
  writing its original transcript, which Crow finds by id. Every other harness
  starts a new conversation in the root, and the old one stays in the session's
  history:
  - Grok's `-c` and `muse resume` reopen the last session in the *current*
    folder, so from the root they would reach someone else's session or none.
  - Antigravity ignores the id.
  - Codex, Cursor and OpenCode resume by id, but nobody has verified that
    from another folder.
  Flip the property for a harness only with evidence that its by-id resume
  works from a different cwd.
- **Claude:** work sessions relaunch with `--continue`; review/job sessions read
  their prompt file on first launch, then fall through to `--continue` on
  restart (`ClaudeCodeAgent.autoLaunchCommand`, CROW-224 / CROW-317). **Manager
  cold-start** uses resume-by-id (`claude --resume <id>`) from the persisted
  harness conversation id, never cwd-scoped `--continue` — extra Managers share
  no unique worktree (CROW-1281, [ADR 0028](adr/0028-manager-resume-by-id.md)).
- **Cursor:** review/job sessions read their prompt file on first launch, then
  resume with `--continue` on restart (`CursorAgent.autoLaunchCommand`, #829);
  `.work` launches bare (deliberate — the user types into the TUI). **Manager
  cold-start** uses `--resume <chatId>` when Crow has captured one (CROW-1281).
  Cursor CLI
  **2026.08.26** added `agent persist` (keep running after disconnect;
  `/detach`, `agent persist attach`, `list`/`stop`, `--resume`). That is **not**
  a missing `--continue` and is **not wired** (CROW-1175). Persist is Cursor's
  own tmux wrapper (`tmux -L cursor-agent`); it no-ops when `$TMUX` is already
  set — which every Crow pane has — so launching `agent persist` from Crow
  would never persist. After `/detach` there is no TUI for `crow send` to
  paste into. `crow recreate-terminal` keeps relaunching with `--continue`.
  See the persist re-check row below.
- **Codex:** review/job sessions read their prompt file on first launch, then
  resume on restart; `.work` also resumes rather than dropping into a bare TUI
  (`OpenAICodexAgent.autoLaunchCommand`, #830 — the earlier MVP no-resume pin is
  retired). **Restarts resume by id (CROW-1542):** `codex resume <id>`, where
  the id is the session's recorded `harnessConversationID` (hook capture), else
  the newest rollout whose `session_meta` has this worktree's `cwd`, is not a
  subagent (`source` `{"subagent":…}` / `{"internal":…}`, a non-`user`
  `thread_source`, `parent_thread_id`, or `session_id` ≠ `id`), carries this
  launch's `model_provider`, and was created after the Crow session
  (`CodexSessionThread`). With none, a fresh TUI, never `--last`: `--last` is
  Codex's pick, and it reopened the Guardian auto-review subagent's thread in
  two worktrees and another worktree's thread in a third. **Manager cold-start** uses `codex resume <id>` when Crow has
  captured the thread, never cwd-scoped `resume --last` (CROW-1281) — but only
  when the rollout's recorded `model_provider` matches the launch's; otherwise
  (or when it can't be read) a fresh TUI, because Codex 0.166 refuses a
  cross-provider resume by id (#1409, ADR 0030 amendment).
  **Provider changes on ≥ 0.167.0** (openai/codex#58202): `resume --last` and
  by-id resume now *find* a thread recorded under another `model_provider` and
  open it read-only behind a `🔒` notice (`c continue in new chat · n start
  fresh · esc other chats`) with the composer disabled. A `crow send` there is
  dropped, or fires a shortcut. Crow no longer runs `--last`, and every resume
  it launches (Manager, `.work` / `.job` / `.review` restart, `crow
  recreate-terminal`) drops a thread recorded under another provider before
  launch (CROW-1409, CROW-1542), so it doesn't reach the notice.
  `CodexStartupPromptWatcher` still answers `n` as the backstop when that gate
  guesses wrong on 0.167 (CROW-1425; see Startup prompts).
  **Provider changes on ≥ 0.168.0 regress (CROW-1521).** The notice is gone
  for both directions Crow hits. A resume now loads the thread's *saved*
  provider and validates it first (`ConfigManager::load_for_resume`,
  `app-server/src/config_manager.rs`, openai/codex#57840 / #59503). Routing
  toggled **on** (`-c model_provider=crow-corveil` ≠ the saved provider) fails
  from **0.168.0** with *"Cannot change this thread's model provider from `A`
  to `B` on resume."* Routing toggled **off** (the saved `crow-corveil` is no
  longer configured) fails from **0.169.0** with *"This chat uses model provider
  “crow-corveil”, which is no longer configured."* (`modelProviderNotConfigured`).
  Either way Codex prints the error and **exits 0**, so the pane is back at the
  shell: no `|| codex` fallback catches it, the startup-prompt watch has
  nothing to answer, and a later `crow send` is typed at the shell prompt.
  Bisected in a private tmux server on 0.167.1 (notice, both directions) and
  0.168.0 through 0.172.0. The Manager's by-id gate is unaffected (it already
  launches fresh on a mismatch). `-c features.tui_workspace=false` does not
  help. The `.work` / `.job` / `.review` restarts, which used `resume --last`,
  got the same provider gate in CROW-1542 when they moved to resume by id.
- **OpenCode:** review/job sessions run headless `opencode run "$prompt"` on
  first launch, then chain `; opencode --continue` to reopen the same session in
  the TUI on restart (`resumeTUICommand` / `firstLaunchChainedCommand`,
  `OpenCodeLaunchArgs`, #547); `.work` launches bare (a deliberate product
  choice — the user types into the TUI — not a missing resume flag).

### Remote control

`supportsRemoteControl` drives whether the remote-control badge is shown for a
harness's sessions
([`CodingAgent.swift`](../Packages/CrowCore/Sources/CrowCore/Agent/CodingAgent.swift)).
It is **only** a badge input: `crow send` never consults it, so the flag
describes what the UI claims, not what Crow can do.

> **Two different gates, worth knowing before reading a badge.** Work / job /
> review sessions light the badge on `rcEnabled && agent.supportsRemoteControl`
> (`SessionService.launchAgent`), but the **Manager** lights it on the literal
> `" --rc"` appearing in its built command (`ensureManagerSession`, CROW-433).
> So on every harness whose `true` is the `crow send` fake — Cursor, Codex,
> OpenCode, Grok — a Manager shows no badge while that harness's
> ordinary sessions do, even though `crow send` drives both identically. That
> asymmetry predates CROW-1001 and is unchanged by it. Muse joins the same set.
> Antigravity left it in CROW-1428: the Manager gate
> (`ManagerSessionController.managerCommandCarriesRemoteControl`) also counts
> Antigravity's ` --remote-control`, so its Manager badges like Claude's.

- **Claude:** `true`, backed by real `--rc --name` flags
  (`ClaudeLaunchArgs.argsSuffix`). `--name` labels the session in claude.ai's
  Remote Control panel.
- **Antigravity:** `true`, backed by `agy`'s native **session-scoped**
  `--remote-control` (CROW-1428; `agy` 1.2.6+, probed live on **1.4.6**).
  With the Remote Control toggle on, `AntigravityLaunchArgs.remoteControlSuffix`
  is appended to the **interactive** launches: `.work`, the `-c` resume of
  `.job`/`.review`, and the Manager. It is not appended to the first-launch
  `-p` print turn, which is unattended, exits when done, and prints no
  connection URL. What the live probe showed:
  - **Per session.** Two concurrent `agy --remote-control` panes each got
    their own connection, a distinct `antigravity.google.com/r/<id>` URL and
    an `agy`-generated hostname label. `/remote-control off` (or exiting) tears
    the connection down.
  - **`crow send` still works.** Both tmux `paste-buffer` (Crow's path) and
    `send-keys` land in the composer, and a pasted slash command submits
    normally. Crow's own drive path is unchanged.
  - **ADC is unsupported.** With `AGY_ADC_AUTH` set, `agy --remote-control`
    exits **2** (`--remote-control is not supported when using Application
    Default Credentials (ADC)`) instead of starting. The variable usually
    lives in the user's shell rc, where `crowd` can't see it, so the suffix is
    a shell-time guard, `$([ -n "${AGY_ADC_AUTH-}" ] || printf %s
    --remote-control)`. An ADC sign-in launches without RC, as before, and
    the badge then over-claims.
  - **No `--name`.** The connection is labelled by `agy`, not by the Crow
    session name. `sessionRenameSlashCommand` stays `nil`.

  **Not wired:** `agy remote-control start|status|stop`. It is a
  machine-global OS-service daemon that survives logouts and reboots
  (`--session` only scopes it to the login session), outside Crow's session
  model. That is the same brittle-reject class as Codex's
  `app-server daemon` (CROW-1001).
- **Cursor, OpenCode, Grok & Muse:** `true`, but there is **no RC
  flag** — remote driving is `crow send` pasting into the interactive TUI (the
  agent-agnostic path: the `send` RPC handler in `EngineTerminalRPCHandlers.swift` →
  `TerminalRouter.send`). The badge reflects that Crow *can* drive them, not
  that the agent has a native RC protocol.

  Cursor `agent persist` (CLI **2026.08.26**) is **not** native RC and stays
  unwired (CROW-1175), on the same footing as native `codex remote-control`.
  It is TTY-detach via a second tmux server, not Crow's drive path; wiring it
  as the default launch would also change the user's non-Crow `agent` usage.
  Four blockers, any one disqualifying — probed on installed `cursor-agent
  2026.08.31-4057e58` (`--help` + bundled `persistent-session.ts`):

  1. **Already-in-tmux no-op.** If `$TMUX` is set, persist forwards argv to a
     normal `agent` launch. Crow always launches inside tmux (ADR 0001), so
     persist as a Crow launch command would never persist. Fighting that
     means unsetting `$TMUX` and nested tmux (Crow attaching to
     `-L cursor-agent`).
  2. **TTY-detach, not pane-kill survival in Crow.** `/detach` is
     `tmux detach-client`; a `pane-died` hook with `killSession: true` tears
     the persist session down when *its* pane dies. Crow's
     `recreate-terminal` kills Crow's window. Persist would only outlive
     that if Crow were an attach client of a session on Cursor's server —
     which the `$TMUX` guard prevents.
  3. **`crow send` needs an attached TUI.** After detach the Crow pane has
     no composer; persist also requires interactive stdin/stdout. Paste
     works only while attached — Crow's tmux pane already is that.
  4. **Machine-global control plane.** `persist list`/`stop` enumerate every
     `@cursor_managed` session on the `cursor-agent` tmux server. Names are
     `cursor-<workspace-slug>-<hash>-<n>-<rand>`, not Crow session UUIDs.
     Crow's N Cursor sessions plus the user's own persist share that
     server — the same defect class as Codex's app-server daemon
     (CROW-1001 blocker 2).

  Re-check only if persist starts *from inside* `$TMUX` without nesting,
  addresses sessions by an id Crow can scope, and stays paste-drivable
  while detached. Until then `--continue` remains the recreate/restart
  path.

  Grok Build 2.0's Remote Control (`/remote`, added in 2.0.5) is **not**
  per-session RC either, and stays unwired (CROW-1573). It is the
  `codex remote-control` defect class: it makes the whole machine a remote
  target. Probed on **Grok Build 2.0.7** (`grok 2.0.7 (11c359439e88, public
  1.0.98) [unified]`), the unified feed's latest. That build is not on the
  stable channel: stable is still 1.0.98, and 2.0 comes from
  `grok update --channel unified` or `x.ai/cli/unified/install.sh`. The
  probe ran signed out, with two concurrent TUIs in a private tmux server
  and an isolated `HOME`/`GROK_HOME`. Nothing was paired. Four findings:

  1. **No launch flag.** 2.0.7 `--help` has no `--remote`,
     `--remote-control` or session-label option. The only entry point is the
     `/remote` slash command, which describes itself as *"Control this
     machine from your other devices"*.
  2. **The target is the computer, not the session.** The `/remote` panel's
     first section is "This computer": an On/Off toggle and a "Computer name"
     that defaults to the hostname. Devices pair to the computer. One Grok
     window's worker holds the tunnel for the whole machine ("On in another
     Grok window", "Take over this computer"). Per the bundled user guide, a
     controller's turn "follows the `--tools` and `--disallowed-tools` of the
     grok window whose worker holds the connection". The controller speaks
     the agent-host daemon's `AgentHostService` (`ListSessions`,
     `AttachSession`, `CreateSession`, `SendAction`), so a paired phone lists
     and opens any session on the machine, and can start new ones in "the
     connected computer's folders". Crow's N concurrent Grok sessions can't
     be told apart or scoped.
  3. **Persisted, per-`GROK_HOME` state.** Pressing *turn on* in window 1
     failed signed out (*"the relay needs a signed-in login, not an API
     key"*). It still wrote `$GROK_HOME/agent-host/remote-control-workspaces.json`
     listing **both** windows' worktrees, plus
     `remote-control-workspace-stable-paths.json` and `remote-control.lock`.
     The binary also names `remote-control.json` (the enrollment record),
     device and controller keys, `remote-control-name`,
     `remote-control-paused.json` (the pause switch) and
     `remote-control-take-over`. A per-session `GROK_HOME` is no way out:
     that directory also holds the user's login, the MCP mirror
     (CROW-1205), the folder-trust seed and the `-c` session store.
  4. **`crow send` still drives 2.0.7.** A tmux `paste-buffer` landed
     verbatim in both composers, and Enter submitted the turn (it then failed
     only because the probe was signed out). The badge's footing, Crow's own
     paste path, is unchanged.

  Not checked live, because it needs a signed-in login and a paired device:
  whether a turn steered from the phone fires `.grok/hooks/crow.json`. That
  question only matters once the scope defect is gone. Re-check if Grok adds
  a launch flag or setting that scopes RC to one process (with a
  per-session label), and that writes no enrollment state to `GROK_HOME`.
- **Codex was `false` on a premise that turned out to be wrong.** The reason
  recorded here and in ADR 0015 was that "Codex's TUI isn't stdin-drivable the
  way `crow send` fakes RC for the others." Two things were off. First,
  `crow send` never touches stdin: `TerminalRouter.send` → `TmuxBackend.sendText`
  is tmux `load-buffer` → `paste-buffer` → `send-keys Enter`, a **paste into the
  pane**, so a TUI that refuses stdin is not thereby undrivable. Second, Codex
  accepts it. Verified end-to-end against `codex-cli 0.141.0` in a live tmux
  pane (CROW-1001): the pasted payload lands in the composer verbatim and the
  trailing Enter submits it. So Codex sessions were **already** drivable from
  Crow's web UI — `crow send` never consulted `supportsRemoteControl`, which
  only feeds the badge and `remoteControlActiveTerminals` — and the flag was a
  false negative. It is now `true`, on the same footing as the four harnesses
  above.

  The grid row above says "paste", not "stdin", for **every** harness for the
  same reason: the stdin framing is what made this cell wrong for four releases.
  A reader who believes `crow send` writes stdin will keep asking whether a
  given TUI reads stdin, which is not the question.

  Native `codex remote-control` is **not** the reason, and stays unwired. Three
  blockers, any one of them disqualifying:

  1. **Wrong install channel.** `codex remote-control start` refuses on the npm
     build: *"managed standalone Codex install not found at
     `~/.codex/packages/standalone/current/codex` … requires the standalone
     install managed by the Codex installer, because the daemon starts and
     updates app-server from that fixed path."* Crow resolves `codex` by PATH
     walk plus homebrew / `/usr/local/bin` / `~/.local/bin` fallbacks — all npm
     shaped. Every install would need a second Codex, obtained a different way.
  2. **Machine-global singleton, no per-session scoping.** `codex app-server
     daemon` is *the* local daemon on a fixed control socket
     (`~/.codex/app-server-control/app-server-control.sock`); `start` / `restart`
     / `stop` take no port, socket-path, or instance flag. Crow runs N
     concurrent Codex sessions, one per worktree, so one daemon cannot be
     addressed per session — the same defect class the Codex hooks `cwd` match
     had before CROW-1060 gave them per-session UUID scope, moved onto the drive
     path.

     This objection is to the **daemon** form only. The SDK runtime takes the
     other form: one `codex app-server` over stdio per session, a child of the
     session's detached runner ([ADR 0042](adr/0042-codex-on-the-sdk-runtime.md),
     epic [#1866](https://github.com/corveil/crow/issues/1866)). A stdio child
     has no control socket and no machine-wide instance. It carries its
     session's environment (gateway headers, `CROW_SESSION_ID`), and it exits
     when its runner closes stdin. Codex's per-thread writer lock (probed on
     0.179.0 and 0.180.0) keeps a second process off the thread it holds. It needs no
     managed standalone install either: the probe ran a plain release binary,
     so blocker 1 isn't in its way.
  3. **Opposite direction.** `codex --remote <ws://…>` connects a *local* TUI to
     a *remote* app server. Crow's badge claims the converse: this local agent
     is drivable from Crow's remote web UI. Crow already **is** the remote
     surface (browser → `crowd` → tmux), so `--remote` would stand up a second,
     parallel remote surface in front of the same agent, outside Crow's session
     model — and mobile pairing commonly still wants Codex Desktop as a bridge.

  This puts Codex exactly where the gap audit already put Cursor and OpenCode:
  a native RC surface exists, it is heavier than the paste that works, and it
  buys no user-facing capability today.

  **Probed on the installed `codex-cli 0.141.0`, while stable was `0.147.0`** —
  so the three blockers age differently. (3) is architectural and survives any
  version bump; (1) and (2) are 0.141.0 facts and are the sort of thing
  `0.147.0`'s added `remote-control pair` subcommand could move, so re-probe
  them before citing this against a newer build. The badge does not depend on
  any of it: it rests on the `crow send` paste path, so a Codex that fixed (1)
  and (2) would change *how* Crow could honor a `true` badge, not whether it
  should be `true`.

### Auto-permission

- **Claude:** `--permission-mode auto` (`ClaudeLaunchArgs`), the same knob the
  Manager uses ([ADR 0004](adr/0004-manager-auto-permission-mode.md)).
  **Correction (2026-12-10, [#1673](https://github.com/corveil/crow/issues/1673)):
  Claude Code 2.1.339 removed the one-time outside-read question** described
  next. Its changelog: *"Removed auto mode's one-time question before its
  first read outside the working directories;
  `permissions.blockReadsOutsideWorkingDirectories` still blocks such reads."*
  The stall applied to 2.1.257 through 2.1.338. The block setting's stall and
  Crow's launch warning (CROW-1523, CROW-1527, below) still apply. This is from
  the changelog, not a live probe; the terminal tier is frozen
  ([ADR 0015](adr/0015-harness-capability-tiers.md#terminal-tier-frozen-2026-12-10)).
  The text below is the record for those versions. **No
  longer stall-free as of Claude Code ≥ 2.1.257** (CROW-1176): auto mode shows
  a one-time prompt before the first file Read outside the working directories
  (launch cwd + `--add-dir` + `permissions.additionalDirectories`). Crow work
  / job worktrees, review clones under `{devRoot}/crow-reviews/`, and the
  Manager `{devRoot}` each have a different outside-set — sibling checkouts,
  `$TMPDIR`, and `$HOME` (e.g. `gh` creds) are the likely first hits, especially
  on `.review`. There is **no honest pre-answer**: `blockReadsOutsideWorkingDirectories`
  only *blocks* those Reads; `--add-dir` of `$HOME` / `$TMPDIR` / sibling
  trees would be the too-permissive fake (`--add-dir` also loads skills); and
  `--dangerously-skip-permissions` / `bypassPermissions` would also drop the
  same-release Containment Escape rule (cloud metadata / egress evasion /
  cross-tenant — **brittle-reject**, not a Crow gap). Crow still emits
  `--permission-mode auto` and does not paper over the prompt. A live Crow-tmux
  PTY pass on ≥ 2.1.257 remains a human re-check (eval binary was 2.1.232).
  Claude Code **≥ 2.1.259** later added `--permission-prompts none` (deny
  anything that would prompt, while auto still classifies and Containment
  Escape still applies). That is CROW-1176's deny-not-allow sibling, **not**
  `--dangerously-skip-permissions`. It is **print-mode only** (CLI reference:
  "Set who answers permission prompts in print mode"; example
  `claude -p --permission-prompts none "query"`). Crow launches the
  interactive TUI in a tmux PTY, not `-p`, so the flag cannot convert a TUI
  stall into a denial. **Declined (CROW-1215)** — do not emit it. Even if it
  became TUI-legal, applying it on the Manager would deny `$HOME` / `$TMPDIR`
  Reads that today only stall. Re-check only if the flag becomes TUI-legal;
  then evaluate for `.job` only, never Manager.
  **Re-checked 2026-11-25 on 2.1.332 (CROW-1523)** against the 2.1.327
  changes: what counts as inside a working directory changed, and
  `blockReadsOutsideWorkingDirectories` now covers more Bash commands. The
  probe ran a private tmux server, with hooks off so it touched no Crow
  session state, from a `.work`/`.job` worktree, a scratch review clone under
  `{devRoot}/crow-reviews/` and the Manager `{devRoot}`. With Crow's
  defaults it found **no new ask or deny**. Read-tool calls on a sibling
  checkout, `$TMPDIR` and `$HOME` were accepted by the mode
  (`reasonType: mode`). In the Manager, Crow's scaffolded bare `Read` allow
  accepted them (`reasonType: rule`). Bash `cat` of the same paths and a Write
  to `$TMPDIR` were classifier accepts, and `git -C <sibling>` was accepted by
  an allow rule. An in-worktree `git log` isn't treated as outside, even
  though the worktree's `.git` points into the main clone. The CROW-1176
  prompt is **once per host, not per session**. The 2.1.332 binary shows it
  only to an interactive auto-mode session whose `~/.claude.json` lacks
  `hasSeenAutoModeOutsideReadPrompt`. Allowing sets that flag for every later
  session. Choosing to block denies the call **and writes
  `permissions.blockReadsOutsideWorkingDirectories: true` into
  `~/.claude/settings.json`**. On this host the flag was already set, and a
  fresh `CLAUDE_CONFIG_DIR` isn't signed in, so the first-time dialog itself
  wasn't redrawn live. Flipping the user's flag would be a global-config
  mutation. **Change 2 is the new stall, and it only appears with the block
  setting on**, whether an operator set it or picked it at that prompt. Read-tool
  calls outside are then denied (`reasonCode: outsideReadsBlocked`), and
  the Manager's bare `Read` allow doesn't override that. Bash commands that
  name an outside path (`cat $HOME/…`, `cat $TMPDIR/…`, `git -C <sibling>`)
  get an **ask dialog** in auto mode, even over a `Bash(git:*)` allow rule.
  Unattended, nobody answers it. With the operator's Claude sandbox on, the
  sandbox is fenced too, so `gh auth status` fails with EPERM on
  `~/.config/gh`. Writes to `$TMPDIR` still pass. Crow can't pre-answer this
  without the brittle-reject flags, so it warns instead (CROW-1527): when a
  Claude session launches in auto mode, Crow reads
  `permissions.blockReadsOutsideWorkingDirectories` from
  `{cwd}/.claude/settings.local.json`, `{cwd}/.claude/settings.json` and
  `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`; first file
  that sets it wins, as in Claude).
  If it is `true`, Crow logs a `[ClaudeOutsideReads]` line and pushes a
  `claudeOutsideReadsBlocked` notification naming the file, once per session
  and file. It only reads the files and never changes the setting.
  **Behind a gateway, Claude Code ≥ 2.1.319 drops the local-classifier
  fallback (CROW-1426).** A call the server-side auto-mode check can't reach
  is now asked about or denied. Unattended, an ask is a prompt nobody answers
  and a deny is a silently failed `git push` / `gh pr review`. **Probed
  2026-11-11 on 2.1.322** from inside a Crow-launched `.work` session (tmux
  pane, `--permission-mode auto`, `ANTHROPIC_BASE_URL=https://corveil.io`).
  The Corveil gateway **forwards the check**: every assistant turn in the
  transcript carries a `serverClassifierRequest` id, and every tool call,
  unsandboxed ones included, was recorded `permissionDecision: accept`,
  `reasonType: classifier`. No call prompted or was denied, including the
  `git push` of the CROW-1426 branch. So nothing broke by default. Crow
  still exports `CLAUDE_CODE_AUTO_MODE_SERVER=1` on every gateway launch line
  (`ClaudeLaunchArgs.gatewayEnvPrefix` and `setup.sh`'s
  `gateway_launch_prefix`). That keeps the server check on even when the
  user's shell sets `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS`, which would
  otherwise leave only ask/deny. It stays classifier auto mode, not a bypass.
  It goes on the **launch line only**, never `settings.local.json`: Claude
  applies settings `env` over the inherited environment, so an operator whose
  gateway drops the check can still choose the local classifier with
  `CLAUDE_CODE_AUTO_MODE_SERVER=0` in their own `~/.claude/settings.json`.
  A Crow-written local value would outrank theirs. A production Claude
  Manager gets its gateway from `{devRoot}/.claude/settings.local.json`, not
  a launch-line prefix, so it does not get the `=1` pin. It is attended, and
  it is not the stall risk. Rejected, as in CROW-1176:
  `--dangerously-skip-permissions` / `bypassPermissions`, and writing the var
  into `~/.claude/settings.json`.
  Claude Code 2.1.327 announced that an upcoming release **removes the
  local-classifier fallback**, after which each action it would have checked
  is asked about or denied. That would take away the `=0` escape hatch above.
  It hasn't shipped as of **2.1.332** (checked 2026-11-25, CROW-1523), so the
  `=0` re-probe is pending. 2.1.332 sessions behind Corveil still show server
  classifier accepts.
- **Cursor:** `--force --approve-mcps` (`CursorLaunchArgs.autoPermissionSuffix`,
  #829) — approval off + auto-approve MCP. Like Claude's auto mode it imposes
  no sandbox and finishes unattended, but it is **more permissive**: it is
  Cursor's Run Everything mode, with no classifier. Applied to `.job`/`.review`,
  the opt-in work coder view, and the Manager. Deliberately **not**: `--sandbox enabled` (it
  blocks network at the syscall level — `.review`'s `gh pr review`, `.job`'s
  `git push`, and the Manager's `crow`-socket / `gh` / sibling `git worktree add`
  all need network the sandbox would kill; `--sandbox` is left unset so Cursor
  honors the user's own config), `--yolo`, and `--auto-review`.
  **`--auto-review` declined (CROW-1345).** It is now documented and is the
  closer shape to Claude's classifier, but a tmux-PTY probe on `agent
  2026.10.22` showed two blockers. (1) A classifier block ends in a TUI "Run
  this command?" card that waits forever. A sibling `git worktree add` (Manager),
  an in-workspace `rm -rf build/*`, and a push to `main` were blocked; a
  feature-branch push passed fresh but was blocked once the session context
  primed the classifier. (2) A persisted `approvalMode: "unrestricted"` in
  `~/.cursor/cli-config.json` overrides the flag, so the session silently runs
  Run Everything. Fixing that means writing the user's global config
  (brittle-reject). Review clones are already safe from a hostile
  `.cursor/permissions.json` `autoRun.allow_instructions`, because the
  launch-path strip removes the whole `.cursor/` dir.
  Note `--yolo` is skipped only because it is a pure **alias** for `--force`
  (`agent --help`: "Alias for --force (Run Everything)"), not because Crow declines
  Run Everything — `--force` *is* Run Everything, and it is what review sessions
  run under. (`--trust` **is** emitted — but as a per-launch workspace-**trust
  seed**, not an auto-permission flag; see "Gateway env / trust seed / telemetry"
  below. It went interactive in Cursor CLI 2026.07.20, reversing the earlier
  headless-only omission, #890, and covers `.review` too as of CROW-954.)
- **Codex:** honored for `.job` sessions on the **interactive** launch —
  `codex -a never -s workspace-write "$prompt"` (approval off, sandbox
  still bounded; the analogue of Claude's `--permission-mode auto`, **not** the
  full-bypass `--dangerously-bypass-approvals-and-sandbox` / `-s danger-full-access`,
  #830). It is deliberately **not** headless `codex exec`: `exec` is one-shot, so
  for a multi-prompt job it would exit after the first prompt and `JobScheduler`'s
  typed follow-up prompts would land at the shell (which executes prose). The TUI
  stays alive and consumes typed lines as prompts, like every other agent's job
  path. `.work` doesn't take the knob. `.review` runs the inlined skill
  interactively. It is *not* wired to headless `exec`, because `workspace-write`
  blocks network, so `gh pr review` can't post from inside the sandbox.
  Enabling `[sandbox_workspace_write] network_access` would lift that, but it is
  a **global** Codex setting (it would change the sandbox for all of the user's
  Codex usage, not just Crow's), so it stays out.
  **`.review` approvals go to Codex's Auto-review reviewer (CROW-1406).** With
  `reviewAutoPermissionMode` on and Codex **≥ 0.166.0**, the review launch (fresh
  and the `resume <id>` restart) carries root-level `-c approval_policy=on-request -c
  approvals_reviewer=auto_review -c sandbox_mode=workspace-write`
  (`OpenAICodexAgent.autoReviewConfigOverrides`). These are the same three keys
  Codex's own `--approve-for-me` sets. The model asks to run a `gh` call that
  needs network with `sandbox_permissions: "require_escalated"`, which is an
  approval request. The reviewer agent judges it against Codex's risk policy, and only an
  approved command runs outside the sandbox (`orchestrator.rs`
  `BypassSandboxFirstAttempt`, rust-v0.166.0). The sandbox itself never widens.
  A denial goes back to the model as an instruction, not a card that waits. If
  it ends the turn, `Stop` marks the session `.done`, but a review only
  completes on a posted GitHub verdict (`decideReviewCompletions`), so the
  session stays open without a re-kick. The circuit breaker ends the turn with
  an interrupt, which maps to `.waiting` (CROW-1177). Probed in a private tmux
  server on 0.166.0: `/status` reads "Permissions: Workspace (Approve for me)"
  on a fresh launch and on `resume --last`, and the per-launch keys beat a
  persisted `approval_policy = "never"` / `approvals_reviewer = "user"` /
  `sandbox_mode = "danger-full-access"` user config. So the #1345 failure mode
  (a persisted mode silently overriding the flag) does not apply. In
  thread-start terms, a `-c` reviewer is sent explicitly, so the server-default
  changes in 0.165.0/0.166.0 (#56090, #56516) don't replace it. Only managed
  requirements outrank it, and that is an organization policy. The user's
  `~/.codex/config.toml` is never written. Older or unreadable builds get no
  reviewer keys (`CodexVersionProbe.minimumAutoReviewVersion`, fail-closed), so
  they keep the human-gated launch: the review stalls at Codex's first approval
  prompt until someone approves the `gh` call.
  **Two startup screens still need a person, so a Codex review is not yet
  unattended end to end.** The reviewer removes the mid-run approval stalls,
  not these:
  1. *Folder trust.* A review clone is never trust-seeded (attacker-controlled
     head, #843), and 0.166.0 shows "Trust this folder? 1. Trust and continue /
     2. Quit" before the first turn. An explicit `trust_level = "untrusted"`
     entry still shows a screen ("Open restricted / Quit"), a trusted parent dir
     is not inherited by the nested clone, and no flag skips it. The answer is
     saved per clone dir, and the dir is stable per PR (`{repo}-pr-{N}`), so this
     one is asked once per PR.
  2. *Hooks need review.* Once the clone is trusted, Crow's own
     `.codex/hooks.json` (session UUID baked in) has no seeded `trusted_hash`,
     because `CodexTrustSeeder` never runs on `.review`. So each new review
     session in a trusted clone opens on "Hooks need review: 1. Review hooks /
     2. Trust all and continue / 3. Continue without trusting" (probed on
     0.166.0). Choosing 3 also drops `Stop`, so state detection stays off.
     Seeding only Crow's own hook hashes on `.review`, without folder trust,
     would remove this screen. It is not done here, because it changes the
     review trust contract.
  Because a trusted clone stays trusted, every launch path now strips a Codex
  review clone's committed `.codex/` (`shouldStripCodexReviewClone`), not just
  clone prep. Otherwise a `.codex/config.toml` restored by `gh pr checkout`
  would load on the next resume, and its `[auto_review] policy` /
  `extra_policy` / `experimental_policy_template` (keys Crow's `-c` doesn't
  set) would rewrite the reviewer's instructions. `.work` coder-view Auto and
  `.job` (still `-a never`, under which "there is nothing to review") are
  unchanged.
  *On the SDK runtime (crow#1875)* neither screen exists: an app-server has no
  TUI. A Codex SDK review starts in `auto` when review auto-permission is on,
  and Codex's `auto` is on-request approvals with the auto-reviewer, as
  CROW-1406's terminal launch. Its thread `config` marks the clone untrusted with
  `project_doc_max_bytes = 0`, so the PR's `.codex/`, hooks and `AGENTS.md`
  never load even in a clone a person once trusted. Codex lists a project's
  skills even untrusted, so every Codex review (terminal or SDK) strips
  `.agents/` with `.codex/`; a PR's skills can come back only between the
  brief's `gh pr checkout` and the `crow review restrip` after it. The runner checks
  `config/read`'s layers on every load, and crowd refuses a review runner
  whose `start` answer doesn't echo `review_isolation`. A Codex SDK job never
  runs `-a never`: it takes the jobs mode, `auto` or `default`
  ([ADR 0042 §8a](adr/0042-codex-on-the-sdk-runtime.md)).
- **OpenCode:** `autoPermissionMode` is honored for `.job` sessions only, via
  **runtime-probed** flags. `OpenCodeLaunchArgs` runs two independently-cached
  probes: the interactive TUI's `--auto` (probed with `opencode --help`, **no**
  fallback) and the headless-`run` auto-approve (probed with `opencode run
  --help`: `--auto`, else `--dangerously-skip-permissions`). Each flag is omitted
  when its probe doesn't advertise it (#547). Reviews never auto-approve.
  OpenCode 2 still defines `--auto` ("Auto-approve permissions that are not
  explicitly denied") with `--dangerously-skip-permissions` hidden, so the same
  `--help` probes apply unchanged; since CROW-1332 their cache is keyed on the
  binary's mtime + size, so a v1 verdict doesn't outlive an in-place upgrade.
- **Grok:** `--always-approve` + hard `--deny` (`GrokLaunchArgs.autoPermissionSuffix`,
  CROW-1037) on `.work` (coder-view Auto) and `.job` (jobs Auto). Grok's
  `--permission-mode auto` is a *classifier* that still gates `gh pr create` even
  when the ticket asked for it — that is **not** Claude's auto, so Crow Auto maps
  to the bypass (`--always-approve` / `--yolo` / `--permission-mode
  bypassPermissions`) instead. Deny still wins over always-approve, so the
  `rm -rf /` literals stay. Reviews stay human-gated. Auto off is still bare
  `grok`. The exit-2 fallback drops the flags if upstream renames
  `--always-approve`. On Grok Build 2.x, where a bare TUI opens in
  Auto-review, "Auto off" is `grok --permission-mode default` instead, and
  the fallback relaunches in ask (`GrokVersionProbe`, CROW-1572). Auto-review
  itself escalates blocks to an approval card, so it is not used for Crow Auto.
- **Antigravity:** Auto agent mode (`agy` ≥ 1.3.5) via
  `--settings '{"agentMode":"auto"}'` (`AntigravityLaunchArgs.autoPermissionSuffix`,
  CROW-1427). Applies to `.work` (coder-view Auto), `.job` (jobs Auto) and the
  Manager. Auto approves edits and safe commands and runs commands in the
  terminal sandbox. Anything that would leave the sandbox goes to a separate
  reviewer agent first. It is the same shape as Claude's classifier mode, not a
  bypass. Probed on `agy` 1.5.5 in a private tmux server:
  - **`--mode auto` is not used.** It is applied before sign-in loads, so it
    silently falls back to `default`. `cli.log` records `auto mode is
    unavailable`, and under `-p` it prints `not available for this account`.
    Both happen on an account where `/config` and Shift+Tab reach Auto.
    `--settings` is applied after sign-in, is never saved, and **beats a
    persisted `agentMode`** (`plan` in `settings.json` still came up in Auto).
  - **The sandbox blocks** network, `$HOME` and writes under `.git/`. So `gh`,
    the `crow` socket and a sibling `git worktree add` fail inside it, and the
    agent retries them outside. The reviewer approved all three.
  - **An undecided review** (seen on a feature-branch push) soft-denies under
    `-p` and the run continues with exit 0. In the interactive TUI it shows a
    "Run this command?" card that waits until answered. The first `.job` launch
    is `-p`, so it never hangs there. The attended TUIs (`.work`, Manager) can
    answer a card. A `-c` relaunch of a job is an interactive TUI and can wait
    on a card; the default `request-review` mode cards on every command.
  - Hooks fire unchanged (`PreInvocation` / `PostInvocation` / `PostToolUse` /
    `Stop`).
  - **Reviews never get Auto.** The review clone is attacker-controlled, and the
    sandbox-exit reviewer reads the PR's own text. Codex's `.review` does get
    Auto-review (CROW-1406), but a Codex clone keeps a folder-trust gate behind
    its strip. Antigravity's strip is its only defense, and whether it covers
    everything is still an open re-check row. `--dangerously-skip-permissions`
    is never passed: it is
    still a full bypass after 1.5.2 narrowed it to block denylisted commands.
- **Muse:** `--disable-approval` (`MuseLaunchArgs.autoPermissionSuffix`) —
  skip approval prompts, **keep the OS sandbox** (Seatbelt on macOS, bubblewrap
  on Linux). Applied to `.job` / `.review` / Manager when the caller asks.
  Deliberately **not**: `--yolo` (disables approval *and* the sandbox *and*
  trusts the workspace), `--disable-sandbox` (lifts filesystem confinement and
  forces full network). `--trust-workspace` is a *separate* per-launch trust
  seed, withheld from `.review`. `--sandbox-network` is left at Muse's default
  (`proxy-only`); `--disable-approval` should also skip the first-connection
  network prompt — **needs-eval** against a real binary.

### Hooks transport & session scope

All harnesses report lifecycle events by shelling out to `crow hook-event`, but
**where the hook config lives** and **how the session is resolved** differ.

> **`cwd` outranks the baked UUID (#915).** A linked worktree's `.git` is a file
> pointing at the main clone, and project-root resolution follows it — so a
> worktree session loads the **main clone's** `.claude/settings.local.json` in
> addition to its own, and *both* hook blocks fire. A baked `--session <UUID>`
> therefore says which file the command was written into, not which session is
> running. The handler resolves the payload's `cwd` against registered worktrees
> first; a *live* UUID that doesn't own that directory is an inherited copy and
> is **dropped**, since the session that owns the cwd reports the same event from
> its own block. A UUID is still honored when it owns the cwd, when no worktree
> matches (an agent that `cd`s away), when it is the Manager (matched by
> constant, never by path), and when it is not live — that last one is #897's
> stale uuid, which is re-routed by `cwd` rather than discarded.
>
> The inherited block is also removed *at launch*:
> `ClaudeHookRepair.reconcileMainClone` resolves the main clone through the
> gitdir chain and strips its Crow entries unless a live session owns that
> directory, in which case it repairs them in place. That is the half the daemon
> cannot do — a dangling binary fails in `/bin/sh` before `crow` ever runs.

- **Claude** — per-worktree `.claude/settings.local.json`, written per session
  with `hook-event --session <UUID>`, so the session is resolved by **UUID**
  ([`ClaudeHookConfigWriter`](../Packages/CrowClaude/Sources/CrowClaude/ClaudeHookConfigWriter.swift)),
  subject to the `cwd` precedence above.
- **Cursor** — per-worktree `.cursor/hooks.json`, written per session with
  `hook-event --session <UUID>`, resolved by **UUID** (#829,
  `CursorHookConfigWriter`). No global config: Cursor merges global + project and
  runs both, so a global config would double-fire; `removeManagedGlobalConfig`
  migrates users off any a prior Crow installed. Write/remove operate at group
  level and key on a Crow marker, so a user's own hook in the (shared, committed)
  `.cursor/hooks.json` is preserved. An *untracked* file is git-excluded so it
  isn't committed; a repo that already *commits* `.cursor/hooks.json` (where
  exclude has no effect) makes the write skip entirely rather than push a
  machine-local path + dead UUID into the shared repo — that worktree loses
  hook-based state detection (logged; a session-visible warning is a fast-follow).
  This is also what makes the **Manager** hookable — the devRoot isn't
  a registered worktree, so the old `cwd` match could never route it.
- **Codex** — per-worktree `<worktree>/.codex/hooks.json` with the session UUID
  baked into every command (`hook-event --session <uuid> --agent codex`), the
  same UUID-scoped good tier as Cursor/Grok/Muse (CROW-1060).
  **Correction (2026-12-10, [#1669](https://github.com/corveil/crow/issues/1669)):
  Codex doesn't read that file in a linked git worktree.** Since
  [openai/codex#21969](https://github.com/openai/codex/pull/21969) (merged
  2026-05-13), it replaces a linked worktree's project hooks with the main
  clone's `.codex/` layer, and keys hook trust (`[hooks.state."<path>/.codex/hooks.json:…"]`)
  on the main clone's path too. Crow's `.work` and `.job` sessions are linked
  worktrees, so neither the file nor the CROW-1381 trust hashes below are read
  there: no `Stop` → `.done`, no `Interrupt`, no async `PostToolUse`. A
  `.codex/hooks.json` in the main clone fires for every worktree session of
  that repo instead, with the wrong session UUID. Review clones are full
  `gh repo clone` checkouts, so they are unaffected. Reproduced offline on
  codex-cli 0.166.0; the loader is unchanged at `rust-v0.175.0`. Recorded, not
  fixed: the terminal tier is frozen
  ([ADR 0015](adr/0015-harness-capability-tiers.md#terminal-tier-frozen-2026-12-10)),
  and Codex reaches the SDK path through epic
  [#1866](https://github.com/corveil/crow/issues/1866)
  ([ADR 0042](adr/0042-codex-on-the-sdk-runtime.md)). The rest of this entry
  describes what Crow writes, for a terminal launch and, since crow#1872,
  before an SDK Codex session's runner starts (`CodexSharedSetup`).
  `config.toml`
  carries `[features] hooks = true` (enables the hook subsystem so the project
  file loads); the deprecated `codex_hooks` key and the legacy `notify` bridge
  line are stripped at boot. The old global `$CODEX_HOME/hooks.json` writer is
  retired — its managed entries are cleaned once at daemon boot
  (`removeManagedGlobalConfig`, mirroring Cursor/Antigravity), because Codex
  layers project hooks atop the global file and running both would double-count.
  The `notify`→`CodexNotifyCommand` bridge is gone: the per-worktree `Stop` hook
  drives `.done` on its own (`CodexSignalSource`). `Interrupt` (Codex ≥ 0.150.0,
  #40511) is registered **sync** and maps to `.waiting` — a cancelled turn must
  not satisfy job completion (`JobScheduler.finishDecision` keys only on
  `.done`). Write/remove follow the
  Cursor/Muse protections — a git-tracked or non-Crow-owned `.codex/hooks.json`
  is left untouched (a user may ship one; it isn't conventionally gitignored),
  an untracked Crow write is git-excluded. Auto-launched **`.work`/`.job`
  worktrees and the Manager devRoot** additionally get per-worktree
  **project-trust** seeded into `config.toml` (`[projects."<worktree>"]
  trust_level = "trusted"`, `CodexTrustSeeder`) so Codex's folder-trust gate
  never blocks an unattended launch — and so the project hooks actually load
  (project hooks run only in trusted folders). Folder trust alone is not
  enough: Codex also runs each non-managed hook only when `config.toml` holds
  a matching `[hooks.state."<worktree>/.codex/hooks.json:<event>:0:0"]
  trusted_hash`, and shows *"Hooks need review"* (or, in `codex exec`, skips
  the hook) otherwise. So the same seed also writes those hashes for the
  hooks.json Crow generates for the session (CROW-1381; the hash is
  reproduced in `CodexHookTrust`). They are hashes of Crow's own commands, so
  a hooks.json Crow didn't write stays gated, and `removeHookConfig` prunes
  them when the session goes. **`.review` clones are
  deliberately not trust-seeded** — their working tree is `gh repo clone` output
  at the PR author's head (attacker-controlled), and trusting it would arm a
  committed `.codex/hooks.json`; they fall back to Codex's folder-trust prompt
  (the human-gated path), and `prepareReviewClone` strips any committed
  `.codex/` as defense-in-depth (#843). Every launch path strips it again
  (`shouldStripCodexReviewClone`, CROW-1406), because a person who answers the
  trust screen trusts the clone dir for good. One consequence: a review clone's
  Crow-written `.codex/hooks.json` won't fire while the clone is untrusted, and
  once it is trusted it still waits on "Hooks need review" (no seeded hash), so
  Codex review state detection is human-gated — matching the review posture.
- **OpenCode** — a **JS plugin** `crow-hooks.js` that subscribes to OpenCode's
  event bus (`session.status` for the busy/idle edges — see
  [Hook async delivery](#hook-async-delivery)) + `tool.execute.*` /
  `permission.ask` hooks and pipes a `{cwd, …}` JSON payload to
  `crow hook-event --agent opencode`. Written **per-worktree** into
  `<worktree>/.opencode/plugins/crow-hooks.js` with the session UUID baked in, so
  the session is resolved by **UUID** — `hook-event --session <uuid>`, exact, no
  `cwd` match (`OpenCodeHookConfigWriter`, CROW-831). The global
  `~/.config/opencode/plugins/crow-hooks.js` Crow installs at boot is a
  **fallback only**: it carries no UUID and **self-suppresses** (its plugin body
  returns no hooks) whenever a per-project `crow-hooks.js` exists, so the two
  never double-fire.
  **OpenCode 2 (CROW-1332).** V2 replaces the `opencode` binary in place and
  "V1 plugin implementations do not run in V2", so the writer **probes the
  installed binary on every write** (`OpenCodePluginGeneration`; the probe cache
  is keyed on the binary's path + mtime + size, so `opencode upgrade --major`
  under a running `crowd` re-probes) and writes the matching body into the same
  `crow-hooks.js`: the V1 function plugin below `2.0.0`, a V2
  `export default { id, setup(ctx) }` object plugin at or above it. An
  unreadable version keeps the V1 body. The V2 body spawns `crow` with
  `node:child_process` (V2 removed `$`), subscribes with `ctx.event.subscribe`
  (filtered to the plugin's own location on the shared server), and uses
  `ctx.tool.hook("execute.before"/"execute.after")` and the `permission.asked`
  bus event. The two scopes carry **distinct plugin ids** (`crow-hooks` per
  project, `crow-hooks-global` for the fallback): V2 registers plugins by id,
  keeps the first and fails duplicates, and loads the global config dir first,
  so a shared id would let the self-suppressing global body win and leave the
  session dark. It **fails closed**: a missing or dead event stream emits
  `BridgeUnavailable` → `.waiting` + a notification — never `Stop`, which would
  complete a job. From **2.3.0** a root's ending is `Stop` only when no
  background subagent is still running: the body also registers the
  experimental `ctx.session.hook("experimental.idle")` (feature-detected) and
  tracks child sessions from stable events
  ([CROW-1464](https://github.com/corveil/crow/issues/1464); see
  [Hook async delivery](#hook-async-delivery)).
- **Grok** — per-worktree `.grok/hooks/crow.json`, written per session with
  `hook-event --session <UUID>`, resolved by **UUID** (#859,
  `GrokHookConfigWriter`). Grok's hook schema is byte-compatible with Claude's
  (`{ "hooks": { "<Event>": [ { "hooks": [ { "type": "command", … } ] } ] } }`,
  verified against `xai-grok-hooks`), and it discovers a *directory* of
  `*.json`, so `crow.json` is a dedicated Crow-owned file overwritten wholesale
  (a user's own `*.json` in the dir is preserved). **Trust caveat:** project
  hooks *require folder trust* (`~/.grok/trusted_folders.toml`) on a release
  build — `GrokTrustSeeder` seeds it for `.work`/`.job` worktrees, never
  `.review` clones. The review-clone strip must cover not just `.grok/` but the
  compat sources Grok also loads by default —
  `.claude/settings.json`/`settings.local.json`, `.cursor/hooks.json`, and the
  project MCP sources `.cursor/mcp.json` + `.grok/config.toml` + **repo-root
  `.mcp.json`** (Grok scans `.mcp.json` from repo root down to cwd). For a
  `.review` clone those are
  **attacker-controlled RCE**, not just double-fire noise, so
  `stripGrokConfigFromReviewClone` neutralizes the *full* discovered surface at
  clone creation (`prepareReviewClone`) **and on every launch path** — every
  launch routes through the shared `prepareWorktreeForAgentLaunch` gate (grep its
  call sites, don't count: today `launchAgent`, `handoffAgent`, `pasteDeferredLaunch`,
  `createManagerTerminal`, and the `send` RPC), so a new path can't open Grok in a
  review clone without stripping. It removes `.grok/`, `.cursor/`, **both**
  `.claude/settings.json`
  **and** `settings.local.json`, and repo-root `.mcp.json`. `settings.json` is a
  compat RCE source too, so it must be stripped on every path (r12): at creation
  the strip runs before `prepareReviewClone` re-writes a bundled-safe one, and on
  the re-strip paths a hostile one restored by `git restore`/`gh pr checkout` is
  removed and left absent (the one-shot creation overwrite can't reach it). The
  review skill lives in `.claude/skills/` (never read by Grok, which inlines it
  into the prompt) and is left in place (#861). Side effect of the re-strip: a
  Grok review clone that reached any launch path then has *no*
  `.claude/settings.json`, so handing that session back to Claude Code (whose
  handoff arm only writes the gateway env) runs the Claude review without Crow's
  bundled permissions — it prompt-gates under default-on `reviewAutoPermissionMode`
  rather than auto-approving. Fail-safe (more restrictive), not a hole. On a local/dev
  Grok build folder-trust is inert (everything trusted), and on release trust
  cascades from a trusted parent, so the strip — not trust-skipping — is the
  durable guard. **Deferred / re-check:** the *global* `~/.claude`/`~/.cursor`
  double-fire (user-controlled config, no Crow session UUID, not RCE), and the
  Grok-**Manager** devRoot case (`writeManagerHookConfig`). The *project*
  handed-off-worktree double-count is **closed** — `stripPriorCompatHooksForGrokHandoff`
  strips the prior agent's compat hooks on handoff and the warm-adopt path writes
  the session's own agent config (#861 r9-r10). Also residual: the Crow-written
  review *inputs* (`.crow-review-prompt.md`, the `.claude/skills/` skill body) are
  one-shot at clone creation, so the same restore vector (`git restore`/`gh pr
  checkout`) can hand a restored session an attacker-authored prompt/skill —
  prompt injection, not RCE, and shared by every review adapter; re-applying them
  on the restart/handoff paths needs the review context those paths don't carry
  (#861 r12 Green).

- **Muse** — per-worktree `.muse/hooks.json`, written per session with
  `hook-event --session <UUID>`, resolved by **UUID** (#1033,
  `MuseHookConfigWriter`). Event names are documented
  (`SessionStart` / `UserPromptSubmit` / `PreToolUse` / `PermissionRequest` /
  `PostToolUse` / `Stop` plus LLM/compact/subagent events). The on-disk JSON
  **shape** was a guess that proved right: Crow writes a Claude-compatible
  `{ "hooks": { "<Event>": […] } }` document, and Meta's
  [hooks page](https://meta-models.github.io/muse-code-sdk/latest/guides/extend/hooks/)
  now documents that format (read 2026-12-26, #1994; not run). `PreToolUse`
  is deliberately not registered (stdout verdict unverified; Antigravity's
  lesson). The same page says `--trust-workspace` is enough to run project hooks,
  and that there is no `muse hooks` command, so the older `muse hooks trust <key>`
  step looks out of date. A review withholds that trust, so its hooks don't run
  and it reports no state.
  A git-tracked or user-owned `.muse/hooks.json` is left untouched.

Every harness now gets **per-session UUID scope** — Claude, Cursor, Codex, Grok,
Antigravity, Muse, and (since CROW-831) OpenCode, whose per-worktree
`.opencode/plugins/crow-hooks.js` carries the baked UUID while the host-global
plugin is a self-suppressing fallback. Codex joined the UUID-scoped tier in
CROW-1060. See [ADR 0015](adr/0015-harness-capability-tiers.md).

### Hook async delivery

- **Claude:** `PostToolUse` / `PostToolUseFailure` fire async; `PreToolUse` is
  intentionally *not* async so it is *accepted* by the daemon before the
  following `PermissionRequest` (`ClaudeHookConfigWriter.asyncEvents`).
- **Codex:** `PostToolUse` fires async **when the installed `codex` is ≥
  0.148.0**, decided once at boot by `CodexVersionProbe`. The daemon re-registers
  Codex with `CodexHookConfigWriter(asyncHooksSupported:)` after the probe, so the
  per-worktree writer emits `async` with the accurate verdict (CROW-999/1060).
  Below that pin every hook is registered synchronously, because a pre-0.148 Codex
  does not downgrade an `async: true` entry — it *skips* it, taking Crow's state
  detection with it.
  The gate is fail-closed (no binary, a hung probe, an unreadable banner → sync)
  and rejects pre-releases of the pin, since async landed mid-alpha
  (`0.148.0-alpha.9`) and an earlier alpha of the same release would still drop
  the hooks. `PreToolUse` stays sync for the same reason it does on Claude — see
  the apply-order caveat below. *Async **timing** was re-checked once the stable
  shipped (`0.148.0` on 2026-08-18; npm `latest` = `0.149.0` on 2026-08-20, so
  the gate now passes on real installs) — **CROW-1065**. The verdict is **safe by
  construction**, not one wall-clock trace: `PostToolUse` is the sole async event,
  and `CodexSignalSource` gives it exactly one mutation — `lastToolActivity`
  (`isActive: false`). That field is excluded from `SessionHookState.persistedSnapshot`
  (no on-disk card-color write) and has no display reader today, while every
  completion-driving field (`activityState → .done`, the notification badge, the
  stop timestamp) is owned by the **sync** `Stop`. So a straggler `PostToolUse`
  whose fire-and-forget `hook-event` lands after `Stop` (the widened #903 window)
  re-populates only reader-less, non-persisted in-memory state — it cannot
  un-complete a `.job`/`.work` turn, delay completion, corrupt the persisted
  sidebar color, or fire a second completion (the retired `notify` bridge is
  stripped and the global config removed, so `PostToolUse` registers once). Pinned
  by `lateAsyncPostToolUseAfterStopStaysDone` / `postToolUseLeavesCompletionFieldsUntouched`
  in `CodexSignalSourceTests`. A literal 0.148.0+ TUI observation remains a nice-to-have
  human re-check, but it can only confirm the ordering the structural argument
  already proves harmless for all orderings. CROW-1177 keeps `PostToolUse` as the
  sole async event: `Interrupt` is registered sync.*
  **`Interrupt` (CROW-1177)** is a new Codex event (0.150.0 `#40511`; executor
  coverage in 0.152.0 `#41432`). It fires on the **abort** path only
  (`run_turn_interrupt_hooks` before the interrupted-abort event) — `Stop`
  still fires only on natural completion (`run_turn_stop_hooks`), so the two
  are exclusive. Crow maps `Interrupt` → `.waiting` (not `.done`): a
  cancelled turn (Esc / Ctrl+C) must not complete a `.job`. A `crow send`
  paste while working is **not** an abort: the TUI submits it as a
  `turn/steer`, so it fires `UserPromptSubmit` inside the running turn and
  never fires `Interrupt` (CROW-1344). Official
  hooks docs still omit `Interrupt` and still claim async command hooks are
  unsupported — that page is stale vs source; the pin is
  `codex-rs/hooks/src/engine/discovery.rs` (`interrupt_normalizes_timeout_and_supports_async_execution`)
  plus the 0.150.0 / 0.152.0 changelogs. Crow does **not** emit `async: true`
  on `Interrupt` even though upstream honors it: the event mutates
  `activityState`, so an async delivery that landed after `Stop` would
  un-complete a turn and reopen the CROW-1065 proof. Timeout is written as 3s
  (upstream default 1s, clamp 3s); `hook-event` is a local socket RPC, so the
  clamp does not skip the command. Unknown `Interrupt` keys are ignored by
  pre-0.150 `HookEventsToml` (no `deny_unknown_fields` on that struct), so
  emitting the event is fail-closed for older Codex — the other six hooks
  still load. The mapping is pinned by
  `interruptFromWorkingMarksWaitingWithoutCompleting` /
  `interruptThenUserPromptSubmitResumesWorking` /
  `interruptDoesNotUncompleteADoneTurn` /
  `steeredPromptMidTurnNeverCompletesBeforeStop`.
  **Usage limit (CROW-1541).** A turn that fails at the account's usage limit
  fires **no `Stop` and no `Interrupt`**, only `UserPromptSubmit` (captured on
  0.166.0 against a local 429 `usage_limit_reached`), so no hook moves the
  card. The rollout records it: `task_complete` with
  `error.codex_error_info: "usage_limit_exceeded"`, after a `token_count` whose
  exhausted `rate_limits` window carries `resets_at`. `UsageLimitMonitor` reads
  that tail (the pane's `■ You’ve hit your usage limit…` cell only when no
  rollout is found) and sets `usage_limit` / `agent_state: usage_limited`,
  activity `.waiting`. The first limit also opens an "Approaching rate limits"
  picker whose highlighted row switches the model, so a pasted prompt's Enter
  changed the model and the prompt was lost: auto-respond now holds prompts
  and sends them one at a time after the reset, pressing Esc on that picker
  first. Other harnesses are not detected yet.
  **`instant_interrupt` (CROW-1344).** Codex turned this feature on by default
  in 0.162.0 (`#51812`). It changes how a steer lands, not whether `Stop`
  fires early. Each step gets a `preempt` token, and `watch_user_input` cancels
  the in-flight sampling stream as soon as user input is queued. The step then
  returns `needs_follow_up: true` (not `TurnAborted`), the queued input is
  drained inside the same turn through `inspect_pending_input`, which runs
  `UserPromptSubmit`, and `run_turn_stop_hooks` runs only on the
  `!needs_follow_up` branch (`core/src/session/turn.rs`, `rust-v0.163.0`).
  A live TUI trace on **0.163.0** (2026-10-27) confirmed it. A paste plus
  Enter mid-stream gave `UserPromptSubmit` → `UserPromptSubmit` → `Stop`,
  all with one `turn_id` and the essay cut off mid-sentence. A steer during a
  running `sleep` tool gave `UserPromptSubmit` → `PreToolUse` →
  `UserPromptSubmit` → `PostToolUse` → `Stop`, with the tool not killed.
  Esc gave `Interrupt` with no `Stop`, and the next prompt opened a new turn
  (`UserPromptSubmit` → `Stop`). No premature `Stop` reaches a `.job`/`.review`,
  so there is no version gate and no `-c features.instant_interrupt=false`.
  One unrelated window is unchanged: a steer that arrives after the
  post-sampling `has_pending_input` check misses the turn. It becomes a new
  turn after a genuine `Stop`.
- **Cursor:** declares `PostToolUse` / `Notification` async, but the timing is
  "one of the three things to confirm empirically" (`CursorSignalSource`).
- **OpenCode:** event *names* are verified, and the "done" signal is now the
  **canonical `session.status`** rather than the deprecated `session.idle`
  (CROW-1000). Timing measured on **opencode 1.18.5** via headless
  `opencode run`: upstream's `SessionStatus.set` publishes
  `session.status {idle}` and then `session.idle` from the same call — 246 µs
  apart — so the plugin latches on the first `session.status` and ignores the
  compat event, keeping one `Stop` per turn. `session.status` is published on
  *every* status write (three consecutive `busy` events in one observed turn),
  so the plugin acts on transitions only. `busy` now maps to `UserPromptSubmit`,
  which is what closed the real gap: in a live end-to-end run the turn-start
  edge landed **6.65 s before** the first `PreToolUse`, a window the card
  previously spent on a stale `.done`. `retry` is folded into `busy` and never
  reads as done. ⚠️ **Still open:** the probe was headless, so the *interactive
  TUI* claim CROW-545 originally asked about is inferred (same server bus), not
  measured — a TUI job session is the remaining human re-check.
- **OpenCode child sessions are dropped from the card** (CROW-1082; gap
  confirmed 2026-08-13, opencode 1.18.5). The bus is per-server, and
  `session.status` / `session.idle` carry only a `sessionID` with no parent
  link, so a **subagent's** status would otherwise map onto the one Crow session
  UUID like the parent's — a run that delegated to a subagent emitted
  `SessionStart` (child `session.created`), then `Stop` when the **child** went
  idle **1.9 s before the parent finished**, parking the card on `.done`
  mid-turn. `session.created` is the one event exposing the parent link
  (`info.parentID`), so the plugin records every child session's id there and
  then **ignores that id's `session.status` / `session.idle`** — only the
  **root** session (no `parentID`) drives the card, and a child no longer
  re-announces via `SessionStart`. Scoped to the premature-`.done` failure: a
  child's tool hooks still map to working state, which is correct because the
  parent *is* working. On **OpenCode 2 ≥ 2.3.0** the order is inverted: the
  *parent* finishes first and the child reports later (next bullet), so
  dropping child events alone is no longer enough.
- **OpenCode 2 done signal is `session.execution.*`** (CROW-1332). Read from the
  `v2.0.32` source, not measured against a running binary: nothing in V2 core
  publishes `session.status` or `session.idle` (the schemas survive only in the
  public-event inventory, and the migration guide's `session.idle` example is
  stale) — the V2 TUI derives running/idle from `session.execution.started` and
  `session.execution.succeeded | failed | interrupted`. The V2 plugin maps
  `started` → `UserPromptSubmit` and the three endings → `Stop`, except
  `interrupted` with reason `superseded` (a new execution replaces it — the turn
  is still running) or `shutdown` (the server stopping). V2 payloads are
  `{ type, data }`; `session.created`'s `data.parentID` marks children, and an
  unseen id is resolved via `ctx.session.get` because V2 reloads the plugin
  whenever Crow rewrites it. ⚠️ **needs-eval:** the whole mapping against a
  live 2.x TUI.
- **OpenCode ≥ 2.3.0: a root's ending is not done while a subagent runs**
  ([CROW-1464](https://github.com/corveil/crow/issues/1464)). The earlier
  open question (does a parent's execution span its children's on V2?) is
  answered by upstream: **no**, from **2.3.0** (anomalyco/opencode#63382).
  Every subagent runs in the background, the tool returns the child's
  `sessionID` at once, the root's execution ends while the child works, and
  each child report wakes the root for a new execution. Mapping the root's
  `succeeded` straight to `Stop` would park the card on `.done` (and complete a
  job, ADR 0015) before the work exists. The V2 body now decides a root ending
  in two layers and emits `Stop` only when both find nothing outstanding:
  **(1)** the experimental `experimental.idle` session hook (first shipped
  **2.2.1**, #59437; read from the `v2.3.2` source). It runs inside the drain
  just before the session goes idle, before `succeeded` is published, and lists
  the `background` work still running. A report from the current execution
  decides a `succeeded`: any entry other than `kind: "shell"` holds `Stop`
  (`subagent`, `codemode`, `image`, **2.4.0**'s `video`, or an unknown future
  kind). Shells are excluded on purpose, as upstream's own TUI "Session done"
  excludes them (`notifications.ts`), because a dev server never finishes. A
  video job does finish: the provider poll gives up 2h after submission, and a
  restart re-tracks the job and still wakes the session (CROW-1522).
  **(2)** Children tracked from stable events (from `session.created` with
  `parentID` until they end an execution) decide every ending the hook does not
  report: `failed` and `interrupted` (the hook skips both, and on 2.3.0 Escape
  no longer cancels children), and a `succeeded` with no report from the
  current execution (hook missing, renamed or rejected, or the plugin reloaded
  mid-turn). An automation's `{ subagent }` run (`ses_aut_*`, **2.4.0**) is
  not tracked: it reports to no one, so it would hold the root forever. A held
  ending emits nothing, so the card stays working (or
  `.waiting` on a child's permission prompt). The root's next ending emits the
  `Stop`. Below 2.3.0 both layers find nothing outstanding at the root's end,
  so behaviour is unchanged. Known edges: a background shell does not hold, so
  a finite one can end a turn early and its report then reopens it. A user
  interrupt with children left running stays working until a report wakes the
  root. A **2.4.0** automation that prompts the creating session after its
  `Stop` reopens the card for one more turn. On a `.job` that is work after
  `.completed`, so automations are off for `.job`/`.review` (CROW-1526): the
  per-project plugin asks `crow get-session` for the session kind and removes
  every `automation`-namespace tool with `ctx.tool.transform` unless the kind is
  `work` or `manager`. The removal is registered before the lookup and stays
  when the lookup fails. `OPENCODE_CONFIG_CONTENT` was no lever (the shared
  server reads it), and a Crow-owned `.opencode/opencode.jsonc` is the very
  file a repo can track.
  ⚠️ **needs-eval:** the event order (root `succeeded` vs child end vs
  the report-woken root turn) is read from the source and pinned by
  `OpenCodeV2PluginRuntimeTests`, not yet measured on a live 2.3.x TUI.

> **Apply-order caveat (#903).** Since `crow hook-event` became fire-and-forget,
> `PreToolUse` being non-async only guarantees the daemon *accepts* it ahead of
> `PermissionRequest` — it no longer guarantees the two are *applied* in that
> order. The daemon fans each hook-event connection onto an independently
> scheduled `MainActor` task, so a `PreToolUse`/`PermissionRequest` (or
> `PostToolUse`/`PreToolUse`) inversion can show the wrong card state. The two
> directions differ: a `.waiting` strand while the agent is *working* self-heals
> on the next event, but a `PreToolUse` applied *after* `PermissionRequest` wipes
> the permission badge to `.working` while the agent is *parked at the prompt* —
> and there is no next event until the user answers, so it does **not** self-heal.
> Claude's only backstop is a separate `Notification(permission_prompt)` re-raising
> the badge, read verbatim from the payload (never synthesized); a build that
> doesn't emit it leaves the card `.working` for the whole prompt. Claude-specific
> (Cursor keeps a `PermissionRequest` case for parity but doesn't emit it). The
> reorder window is a few milliseconds; the durable fix is per-session server-side
> sequencing of hook-event application, tracked as the daemon-side follow-up to
> #903. A pure client-side signal-source guard can't resolve it — the event
> carries no ordering key and `PermissionRequest` carries no verified tool
> identity to match against — so none is attempted.

### MCP (Jira and beyond)

- **Claude:** the initial prompt tells the agent to fetch Jira work items via the
  **`jira` MCP server** (`jira_get_issue`, `jira_*` tools), not `acli`
  (`ClaudeLauncher`, CROW-522). MCP server config lives in Claude Code's own
  `~/.claude.json` (which `ClaudeTrustSeeder` merges into for trust). This is the
  cross-backend prompt-routing case from
  [ADR 0005](adr/0005-task-and-code-backend-protocols.md) (Jira task + GitHub
  code): the ticket is fetched via MCP while the PR is still opened with `gh`.
- **Cursor:** the `jira` MCP is **bridged** — `CursorMCPConfigWriter` copies the
  user's `jira` server from `~/.claude.json` (root `mcpServers` or the default
  project-local `projects[<path>].mcpServers`) into `~/.cursor/mcp.json` (#829).
  Cursor's CLI has **no `cursor-agent mcp add`** on the audited build, so the
  config is file-based, not a CLI call; unattended runs add `--approve-mcps` so
  the bridged server auto-approves, and the `CursorLauncher` prompt instructs the
  `jira_*` MCP tools (with `acli` as a fallback), matching Claude. It runs
  **when a Cursor agent actually launches** (worker auto-launch, Manager,
  handoff, and the brand-new-terminal deferred paste / `crow send` via
  `AgentLaunch`), not at boot — so it fires for Cursor selected via config *or*
  per-session (`handoff-agent`, the Manager picker), and never copies the token
  onto a box that merely has a binary named `agent` — doubly so since CROW-989,
  where such a binary must also pass the identity probe to register as Cursor.
  The bridged entry is Crow-marked (a top-level `x-crow-managed` list, so the
  server def stays byte-identical to Claude's): a user's own `jira` is never
  clobbered, and the copy is withdrawn only when `~/.claude.json` parses cleanly
  with no `jira` (an unreadable read is left alone). No-op when no Jira MCP is
  configured.
- **Codex:** the `jira` MCP is **mirrored** — `CodexMCPWriter` copies the user's
  `mcpServers` from `~/.claude.json` into Codex's `<codexHome>/config.toml`
  (`[mcp_servers.*]`), installed at daemon boot from `LaunchScaffold` and gated by
  `defaults.mirrorClaudeMCPToCodex` (default on; #830). Append-only — a server
  hand-tuned in `config.toml` is never overwritten.
- **OpenCode:** the `jira` MCP is **mirrored** too — `OpenCodeMCPConfigWriter`
  copies the user's `jira` server from `~/.claude.json` into
  `<configHome>/opencode.json` (`mcp.jira`), installed at daemon boot from
  `LaunchScaffold` (CROW-831), the file-based analogue of Codex's `config.toml`
  mirror. It un-mirrors when the source `jira` disappears and skips user-authored
  entries via a `0600` provenance sidecar.
- **Grok:** the `jira` MCP is **mirrored** into Grok's native
  `<$GROK_HOME or ~/.grok>/config.toml` (`[mcp_servers.jira]`) by
  `GrokMCPConfigWriter` (CROW-1205). Same launch-gated posture as Cursor: it
  runs when a Grok agent actually launches (worker auto-launch, Manager,
  handoff, brand-new-terminal paste), not at daemon boot, so a box that merely
  has `grok` on PATH never gets the token copy. Merge-preserving / append-only
  — a user-authored `[mcp_servers.jira]` is never overwritten; a `0600`
  provenance sidecar lets Crow refresh or un-mirror its own write. The
  `GrokLauncher` prompt instructs the `jira_*` MCP tools when a Claude `jira`
  source is present, and keeps `acli` only as the no-MCP fallback. Grok's
  compat scan of `~/.claude.json` / `.cursor/mcp.json` still exists; this is
  the Crow-owned native table so a Grok-primary install (or
  `[compat.claude] mcps = false`) is not the only path. Review clones still
  strip `.grok/config.toml` (`stripGrokConfigFromReviewClone`).
- **Antigravity:** the `jira` MCP is **mirrored** into Antigravity's user-scope
  `<$GEMINI_CONFIG_HOME or ~/.gemini/config>/mcp_config.json`
  (`mcpServers.jira`) by `AntigravityMCPConfigWriter` (CROW-1207). Official
  `agy` docs name that file for global servers (workspace-local
  `.agents/mcp_config.json` is a different surface — Crow does not write it).
  Same launch-gated posture as Cursor: it runs when an Antigravity agent
  actually launches (worker auto-launch, Manager, handoff, brand-new-terminal
  paste), not at daemon boot, so a box that merely has `agy` on PATH never
  gets the token copy. Merge-preserving — a user-authored `jira` entry is
  never overwritten; a `0600` provenance sidecar lets Crow refresh or
  un-mirror its own write. Remote Claude `url` / Gemini-legacy `httpUrl`
  become Antigravity's `serverUrl`. The `AntigravityLauncher` prompt
  instructs the `jira_*` MCP tools when a Claude `jira` source is present,
  and keeps `acli` only as the no-MCP fallback. Review clones still strip
  `.agents/`, `.agent/`, `_agents/`, `_agent/` and `.gemini/`
  (`stripAntigravityConfigFromReviewClone`) —
  attacker-controlled project MCP is a different surface from the user's
  own convenience server.
- **Muse:** the `jira` MCP is **mirrored** into Muse's user-scope
  `~/.config/muse/settings.json` (`mcp_servers.jira`) by
  `MuseMCPConfigWriter` (CROW-1209). Official Muse docs (Configuration
  and context + Extending and automating, confirmed 2026-09-08) name that
  file for MCP — `transport: stdio` (`command`/`args`/`env`) or
  `streamable_http` (`url`/`headers`); Crow writes `mode: "optional"` so a
  down Jira MCP warns rather than aborting the run (Muse's default
  `required` aborts). `settings.json` must include `"schema_version": 1`
  or every `muse` command fails at startup; Crow injects that key when
  creating or rewriting, and never overwrites an existing version.
  Session journals live under `$XDG_DATA_HOME/muse` (`MuseHome.path()`) —
  a different tree. Same launch-gated posture as Cursor: it runs when a
  Muse agent actually launches (worker auto-launch, Manager, handoff,
  brand-new-terminal paste), not at daemon boot, so a box that merely has
  `muse` on PATH never gets the token copy. Merge-preserving — a
  user-authored `jira` entry is never overwritten; a `0600` provenance
  sidecar lets Crow refresh or un-mirror its own write. The `MuseLauncher`
  prompt instructs the `jira_*` MCP tools when a Claude `jira` source is
  present, and keeps `acli` only as the no-MCP fallback. Review clones
  still strip `.muse/` + `.agents/` (`stripMuseConfigFromReviewClone`).
  `mcpServers` is the current settings key, and `mcp_servers`, which Crow
  writes, is accepted as the older spelling. Muse now also reads a project
  `.mcp.json`, in a trusted workspace only, which a review never is (docs,
  read 2026-12-26, #1994).

### Review (`/crow-review-pr`)

`SessionService.buildReviewPrompt` branches on `agentKind`:

- **Claude** gets the terse slash-command form `/crow-review-pr <URL>`; the
  bundled `.claude/skills/crow-review-pr/SKILL.md` supplies the instructions.
- **Cursor, OpenCode & Antigravity** have no slash-command engine, so Crow
  **inlines the whole skill body** into the prompt file (`cursorReviewPrompt`,
  #431; Antigravity wired the same way, #902).
- **Codex** inlines the skill body too (`buildReviewPrompt` `.codex` arm, #830):
  the native `codex review` subcommand only prints local findings and posts no
  GitHub verdict, so it can't satisfy `decideReviewCompletions`. Runs
  interactively. Its approvals go to Codex's Auto-review reviewer when review
  auto-permission is on (≥ 0.166.0, CROW-1406), but the startup screens still
  need a person (see the auto-permission note).
- **Grok** has no slash-command engine either, so `buildReviewPrompt` inlines
  the whole skill body for `.grok` (the same `cursorReviewPrompt` arm as
  Cursor/OpenCode/Codex, #861). A bare `/crow-review-pr <URL>` would never expand
  → never post `gh pr review` → never satisfy `decideReviewCompletions`
  (`buildReviewPromptGrokBranchInlinesSkillBody` guards the regression).
- **Muse** inlines the skill body the same way (`buildReviewPrompt` `.muse`
  arm, #1033). Review clones are **strip-not-trust**: Crow withholds
  `--trust-workspace` (so project hooks/skills/rules do not load) and strips
  `.muse/` plus `.agents/` on every launch path. `.agents/memory/` is
  load-bearing — Muse injects committed project memory even in an untrusted
  workspace. Auto-perm is `--disable-approval` (sandbox stays), never `--yolo`.

The inlined body is **frontmatter-stripped** (`MarkdownFrontmatter.stripped`,
CROW-968). The SKILL file opens with a `---` YAML block because Claude Code's
skill engine requires `name`/`description`; inlined, that made the prompt's first
byte a `-`, which Cursor's commander-based `agent` parsed as a flag —
`error: unknown option '---` — killing every review before it started. The strip
applies **only** to the inlined prompt: the `.claude/skills/crow-review-pr/SKILL.md`
copy written into the review clone keeps its frontmatter, or Claude wouldn't load
the skill at all. `prepareReviewClone` renders the workspace verdict policy into
one body and forks it two ways, so the strip has to sit on the inlined side of
that fork (in `cursorReviewPrompt`), not upstream of it.

### Crow's skills in a session (crow#1989)

Claude Code and Codex look for project skills only up to the root of the git
repository, and a worktree is one, so neither finds `{devRoot}/.claude/skills/`.
Crow names a small plugin on each work, review and job launch instead
([ADR 0044](adr/0044-session-skills-plugin.md)):

- **Claude Code:** `--plugin-dir` in a terminal, the SDK's `plugins` on the SDK
  runtime. Checked on 2.1.358, also with only the `user` setting source.
- **Codex:** `skills/extraRoots/set` on the SDK runtime. A terminal launch has
  no such flag, so Crow keeps a copy in `$CODEX_HOME/plugins/cache/` and turns
  it on with `-c plugins.crow@crow-sessions.enabled=true` (no quotes in the
  key; the version folder must be real, not a symlink). Checked on 0.171.0 and
  0.180.0.
- **The others** get no skills. They can read
  `{devRoot}/.claude/skills/crow-cli/reference.md` as a file.

### Initial-prompt injection

Review/job sessions get a pre-written prompt file (`.crow-review-prompt.md` /
`.crow-job-prompt.md`) inlined via shell substitution on first launch. A preflight
in `launchAgent` refuses to dispatch if that file is missing, for **every**
harness (CROW-439) — it's gated on the prompt-file convention, not on agent kind.

- **Claude:** the prompt file's contents as the final argv, dispatched through the
  deferred `#408` paste path (stash in `pendingLaunchCommands`, paste on
  `.shellReady`).
- **Cursor:** `agent … -- "$prompt"` for job/review (path shell-quoted). The
  interactive TUI takes the positional prompt directly, so no headless `-p` leg
  is needed; `CursorLauncher.launchCommand` feeds the prompt on agent handoff
  (#829). `.work` launches `agent` bare (the user types into the TUI).
- **Codex:** `.job` + `.review` feed the prompt file (`.crow-job-prompt.md` /
  `.crow-review-prompt.md`) as the initial argv via
  `ShellLaunchArgs.evalPromptLaunch` — review inlines the `/crow-review-pr` skill
  body and runs interactively/human-gated, *not* `nil` (#830). `.work` launches
  bare; restarts resume the session's own thread with `codex resume <id>`, or
  start fresh when it has none (`OpenAICodexAgent.autoLaunchCommand`,
  `CodexSessionThread`, CROW-1542).
- **OpenCode:** **run-then-`--continue`** — headless `opencode run "$prompt"`
  consumes the prompt reliably, then `; opencode --continue` opens the TUI with a
  fresh stdin so `crow send` keeps working (#547).
- **Grok:** **split by kind (CROW-1144, grok 1.0.5).** Seeded `.work` (workspace
  skill / handoff) uses positional `[PROMPT]` — *"Initial prompt for the
  interactive session"* — via `evalPromptLaunch` with `--`, so the TUI is
  steerable from turn one. Guarded at 128 KiB (`GrokLaunchArgs.argvPromptByteLimit`);
  a larger seed falls back to the headless chain rather than `ARG_MAX`. Unattended
  `.job`/`.review` keep **run-then-`-c`**: headless `grok --prompt-file <path>`
  then `; grok -c`. `--prompt-file` (not `-p "$prompt"`) so a large inlined
  review-skill body never becomes argv (#861). The 2026-07-25 probe's claim that
  even a positional prompt forced headless is **false for 1.0.5** — only `-p` /
  `--prompt-file` / `--prompt-json` are headless, and a "turn" is a full agentic
  loop, which is why chaining `-c` behind `--prompt-file` blocked every Grok
  `.work` TUI. Unseeded `.work` (restart / no ticket seed) still launches `grok`
  bare.
- **Antigravity:** `agy -p "$prompt"` for job/review (path shell-quoted); the
  tmux PTY means the non-TTY `-p` stdout-drop doesn't bite. Restart resumes with
  `-c`. `.work` launches `agy` bare (#902).
- **Muse:** **exec-then-`resume`** — headless `muse exec --prompt-file <path>`
  consumes the prompt (any prompt arg is headless-only), then `; muse resume`
  reopens the workspace session in the TUI with a fresh stdin. Uses
  `--prompt-file` (not a `$(cat …)` subshell) so a large inlined review-skill
  body never becomes a giant argv. `.job`/`.review` only; `.work` launches
  `muse --trust-workspace` bare. `muse resume` without a session id is assumed
  workspace-scoped most-recent (same heuristic as Antigravity's `-c`) —
  **needs-eval** against a real binary. `muse exec --session-id` exists but
  is unused: Crow does not capture the exec session id.

`ShellLaunchArgs.evalPromptLaunch` builds Claude, Cursor, Codex, OpenCode,
Antigravity, and **Grok's seeded `.work`** (positional `[PROMPT]`, CROW-1144).
Grok `.job`/`.review` still read the prompt from a path (`--prompt-file`) and
so never become argv. It wraps the prefix in `eval "…"` and escapes `"`, `$`,
`\` and backtick in it first, so a prefix parses as it would pasted bare. A
seeded Antigravity Manager's `--settings '{"agentMode":"auto"}'` and `$(…)`
Remote Control guard broke there before that escape (CROW-1603). Its
`endOfOptions` flag adds a literal `--` before the prompt so a body starting
with `-` arrives as an operand instead of an option (CROW-968). It is **opt-in per harness, deliberately not a global default** —
`--` is a convention, not a guarantee, and a parser that treated a bare `--`
as a prompt word would corrupt every launch on that harness. Enabled today for
**Cursor** (both `CursorAgent.autoLaunchCommand` and `CursorLauncher.launchCommand`)
and **Grok's `.work` seed** (`GrokLaunchArgs.interactiveSeedCommand`). Cursor
verified against the installed binary: `agent --list-models --bogus` errors,
`agent --list-models -- --bogus` parses clean. Grok 1.0.5 clap: `grok --bogus`
errors with tip *"use '-- --bogus'"*. Check the CLI before enabling it anywhere
else.

### Startup prompts (Codex, CROW-1410)

Codex can stop before its first turn on a full-screen prompt that needs a
keypress, which stalls every launch nobody is watching: jobs, reviews, seeded
Scratch Managers, handoffs. Three screens matter. The first two were read from
the `rust-v0.166.0` source of openai/codex and reproduced on codex-cli
**0.166.0** in a scratch `CODEX_HOME` (offline: a dummy `requires_openai_auth =
false` provider plus a `model_catalog_json` whose current model carries an
`upgrade`), never against `~/.codex`. The third arrived in **0.167.0** and was
reproduced on 0.167.1 the same way, with two dummy providers (CROW-1425).

| Screen | When Codex shows it | How Crow handles it |
|---|---|---|
| **Update available** (`update_prompt.rs`). Default highlight is *Update now*, which runs `npm install -g @openai/codex` | `version.json` names a newer release, and **no prompt was passed on argv** (`lib.rs` skips it then). So it blocks Managers and every `resume`, not seeded launches | Suppressed by a per-run key: `-c check_for_update_on_startup=false` (`CodexStartupNotices.configOverrides`), on every Crow Codex launch: `OpenAICodexAgent` (all kinds, fresh and resume, Manager), `CodexLauncher` (handoff), `setup.sh` `launch_codex`. Verified: with a pending `9.9.9`, the bare launch shows the screen and the override opens straight to the composer. It also stops Codex's in-session "new version" notice |
| **Model migration** (`model_migration.rs`, *"Meet GPT-6 Sol … 1. Try new model / 2. Use existing model"*) | The server's model catalog gives the current model an `upgrade`. Shown **with or without** a prompt on argv | **No key exists.** `startup_prompts.rs` skips it only when `notice.model_migrations[<current>] == <target>` (or for the two retired `hide_gpt5_1…` slugs). Both slugs come from the catalog fetched at startup, so no override can be written in advance (verified: `-c notice.model_migrations.crow-old=crow-new` suppresses only that exact pair). Crow reads the pane instead (`CodexStartupPromptWatcher`) and presses `2`, then Enter, which keeps the current model. Codex writes the ack to `config.toml` itself, as it would for the operator |
| **Read-only provider notice** (0.167.x only: from 0.168.0 / 0.169.0 the resume exits instead, CROW-1521; `chatwidget/provider_error.rs`, openai/codex#58202). `🔒  Continue in a new chat` / *"This chat uses A, but Codex now uses B, so this chat is read-only."*, or `🔒  Model provider unavailable` / *"This chat uses model provider “crow-corveil”, which is no longer configured."*, over `c continue in new chat · n start fresh · esc other chats` | A resume (by id; `resume --last` before CROW-1542) opens a thread recorded under a `model_provider` the launch can't continue. For Crow that means toggling `--codex-upstream` routing: on gives the mismatch title, off gives *unavailable*, because the per-run `crow-corveil` provider is gone. The composer is disabled, so typed text never lands. Letters other than `c` / `n` are dropped | **No key exists** (the provider comes from the thread). The watch presses `n` (*start fresh*), which reproduced on 0.167.1 as a clean composer with the launch's flags (`-a never -s workspace-write` included), the outcome 0.166 gave on its own. Not `c`, which fills the new composer with a draft of the old transcript that a later `crow send` would be appended to. The policy titles (`Model provider blocked by policy`, no `c` shortcut) are answered the same way |

The watch is armed wherever a Codex launch is typed into a pane (grep the
`armAgentStartupChecks` call sites, CROW-1527), keyed on the `check_for_update_on_startup` override
being in the command (`CodexStartupNotices.isCodexLaunch`). It polls the visible
rows once a second for 180s. It answers the migration screen only when the
bottom three non-blank rows are exactly the two options and the `enter/esc
confirm` hint, and the provider notice only when its key hint is the bottom
(re-joined across up to three rows, since a narrow pane such as a phone wraps
it) with a pinned `🔒` title at most ten rows above. So a transcript that quotes
either screen never matches: the composer is always the bottom of a running
session. Answering the migration screen doesn't end the watch, because Codex
resumes the thread after it and the provider notice can still follow; answering
the provider notice does, since nothing follows it. `2` matters: Enter and Esc both confirm the *highlighted*
option, and *Try new model* is highlighted first. It re-answers a lost keypress
up to three times. When the current model has left the catalog, the screen has
no keep-current option (`enter/esc continue`); every answer switches models, so
Crow presses nothing and marks the session `.waiting` for the operator. Each
screen gets its own three re-answers.

**Re-checked on codex-cli 0.172.0 (CROW-1521).** 0.171.0 turned the TUI
workspace on by default (`features.tui_workspace`, openai/codex#61352). Probed
in a private tmux server with a scratch `CODEX_HOME`, inline as Crow launches
(`alternate_on=0`): a fresh seeded launch, a `.job`-shaped launch (`-a never -s
workspace-write` plus the eval'd prompt), `resume --last`, and a 50-column pane.
The migration screen's three bottom rows are byte-identical to 0.166.0 and the
watch's `2`, Enter keeps the current model on all of them. With a pending
`9.9.9`, the bare launch still shows the update screen and the override still
hides it. The workspace adds nothing at startup: its "Agent command center"
opens only when `←` is pressed on an empty composer (the hint row reads `← for
agents · ? for shortcuts`). A `crow send` paste lands in the main composer
and submits. With the command center left open by the operator, the paste is
ignored and the following Enter opens the highlighted task, the same class as
any other Codex overlay. No per-launch `features.tui_workspace=false` is
needed. One new non-blocking item: every Crow launch passes `-c`, so 0.172
runs the TUI in embedded mode and shows a `⚠ 1 warning · f2 to view` badge
("Running without the shared background server: command-line configuration
overrides … requires embedded mode"). It is not a screen and needs no key. The
**read-only provider notice no longer appears** from 0.168.0 / 0.169.0: the
resume exits instead (see [Resume](#resume--continue)). The watch's notice
matching stays for 0.167.x.

Other startup screens need nothing: folder trust and per-hook trust are seeded
(`CodexTrustSeeder`, CROW-1381), and the GovCloud guidance screen
(`notice.hide_gov_cloud_guidance`) appears only when the account itself needs GovCloud guidance. It is not
suppressed: the screen couldn't be triggered here to prove that key works.

### Gateway env / trust seed / telemetry

Three capabilities the protocol doesn't abstract — historically Claude-specific
and gated on Claude identity (`if …kind == .claudeCode`). Trust seeding now has
bounded per-harness analogues (Cursor's `--trust`, Codex's `config.toml`), and
the AI gateway has a Codex leg of its own shape (below, CROW-1407). The
`ANTHROPIC_*` gateway env and telemetry legs remain Claude-only (gating is
exhaustive, including the two Manager gateway writes noted below):

- **Trust seeding** — `ClaudeTrustSeeder.seedTrust` pre-trusts the worktree in
  `~/.claude.json` so the "Do you trust the files in this folder?" dialog never
  blocks an auto-launched session (CROW-600). Every launch path seeds through
  `seedTrustIfNeeded` inside the shared `prepareWorktreeForAgentLaunch` gate.
  `rg prepareWorktreeForAgentLaunch` for the current set; don't restate a count
  here. This bullet's old "four call sites" missed `pasteDeferredLaunch` and the
  `send` RPC (CROW-959). One seed sits **outside** the gate:
  `SessionSurfaceController.hydrateState` re-adopts a Claude Manager's existing
  terminal (so `createManagerTerminal` never runs) and calls
  `ClaudeTrustSeeder.seedTrust` directly on the Manager's cwd and, for an extra
  Manager, its `--add-dir` devRoot (`ManagerIdentity.additionalDirectory`).
  `rg 'TrustSeeder.seedTrust\('` lists every direct seed.
- **Trust seeding (Cursor)** — the per-launch analogue of the Claude seed:
  `CursorLaunchArgs.trustSuffix` appends `--trust` to **every** Crow-driven launch
  (auto-launch, Manager, and the handoff one-shot), so no worktree blocks on
  Cursor's folder-trust dialog (CROW-890). **`.review` included as of CROW-954**,
  reversing the original carve-out. The carve-out assumed the dialog would act as
  review's human gate; both halves of that assumption were wrong. Review launches
  already carry `--force --approve-mcps` (`reviewAutoPermissionMode` defaults on),
  so the only available answer at the prompt is "trust", after which nothing is
  gated anyway — and `--force` does **not** suppress the prompt (the CROW-890 note
  left this "unverified"; observed on `agent 2026.08.04`, a review session stops on
  "Workspace Trust Required" and waits for a keypress, which is exactly the
  unattended-dispatch failure the seed exists to prevent). The clone's real defense
  is `stripCursorConfigFromReviewClone`, promoted to run on **every** launch path
  via `prepareWorktreeForAgentLaunch` — the same **strip-not-trust** posture Grok
  and Antigravity reviews already use, and consistent with Claude, whose
  `shouldSeedFolderTrust` has always returned `true` for `.review`. **Interactive
  since Cursor CLI 2026.07.20**
  ([changelog](https://cursor.com/docs/cli/changelog), now a 308 to Grok Build's docs, see below); verified against `agent
  2026.08.04` — `agent --trust` under a pty with no `--print` writes
  `~/.cursor/projects/<slug>/.workspace-trusted` with `"trustMethod": "cli-flag"`,
  the same marker the dialog writes on accept. Its `--help` also drops the
  "(headless mode only)" qualifier the
  [param reference](https://cursor.com/docs/cli/reference/parameters) still
  carried. Since 2026-12 every `cursor.com/docs/cli*`, `/docs/hooks`,
  `/docs/agent/security/run-modes` and `/docs/reference/permissions` link
  308-redirects to `docs.grok.com/build/…`: the hooks page is now "Agents Window
  hooks", and the param reference lands on an unrelated self-hosted *worker*
  reference. The links in this doc are kept as the record of what was read when,
  not as live Cursor docs (CROW-1571). **Workspace trust only** — not `--yolo`; auto-permission stays in the
  separate `--force --approve-mcps`.
- **AI-gateway env** — two mechanisms for the workspace's `ANTHROPIC_BASE_URL` /
  `ANTHROPIC_CUSTOM_HEADERS` (CROW-402): `ClaudeHookConfigWriter.writeGatewayEnv`
  writes the env block into `settings.local.json` (Claude-gated at `launchAgent`
  and `handoffAgent`), and `ClaudeLaunchArgs.gatewayEnvPrefix` adds the
  launch-line `export ANTHROPIC_BASE_URL=…` prefix (at `launchAgent`, plus
  `managerCommand`'s no-registered-agent fallback). The headers ride only the
  `env` block, never the typed launch line (CROW-1484), and the block also sets
  `CLAUDE_ENV_FILE` to a static script that unsets `ANTHROPIC_CUSTOM_HEADERS`
  before each Bash tool command (`ClaudeToolEnvScript`), so tool subprocesses
  don't inherit the key. All four `settings.local.json` writes — worker
  `launchAgent` / `handoffAgent` and the **two** Manager writes
  (`createManagerTerminal` + the hydrate path's `writeManagerGatewayEnv`) — are
  **Claude-gated**: a Claude target gets the resolved env; a **compat-loading**
  target (Grok/Codex — `readsClaudeCompatSettings`) gets `resolved: nil`, which
  actively **clears** the block; and Cursor/OpenCode/Antigravity are left
  **untouched** (no write, no clear) because they never read the file, so a clear
  there would be pure rewrite churn (#861 r18). This is not
  cosmetic — the `ANTHROPIC_CUSTOM_HEADERS` can carry an `Authorization: Bearer`,
  and Grok/Codex **compat-load `.claude/settings.local.json`** (the very reason
  the review-clone strip deletes it), so an unconditional write would leak a
  corporate gateway credential into a different vendor's process env on a
  Claude→Grok handoff or a Grok Manager (#861 review r17, Yellow 2). Which
  workspace's gateway applies is resolved
  by worktree path, falling back to the PR's `owner/repo` for review clones,
  which live outside any workspace folder (CROW-891) — see
  [configuration.md](configuration.md#which-gateway-applies).
- **AI gateway (Codex, CROW-1407 / [ADR 0030](adr/0030-codex-through-the-workspace-gateway.md))**
  — Codex does **not** get the `ANTHROPIC_*` block above (that stays cleared for
  it). When the session's gateway (same resolution as Claude: workspace by path
  then PR slug; a tagged Manager → its workspace's gateway, or none — CROW-1478;
  the primary and untagged Managers → `managerGateway`) sets
  `codexUpstream` **and** carries a Corveil key header, every Codex launch gets
  per-run `-c` overrides defining a `crow-corveil` model provider: `base_url`
  = gateway + `/v1`, `wire_api=responses`, `requires_openai_auth=true`,
  `X-Corveil-Upstream` (`auto` reads `$CODEX_HOME/auth.json`), and
  `env_http_headers.X-Corveil-Key=CROW_CORVEIL_GATEWAY_KEY`, plus
  `env_http_headers.X-Crow-Version=CROW_GATEWAY_CROW_VERSION` (CROW-1458) and
  `env_http_headers.X-Crow-Session=CROW_GATEWAY_CROW_SESSION` (CROW-1476), whose
  values are exported with the key. Codex keeps its own
  sign-in in `Authorization`. The overrides carry no secret — they are built by
  `CodexGatewayArgs.configOverrides` (Swift: `launchAgent`, `handoffAgent`,
  `managerCommand` / hydrate) and `codex_gateway_overrides` (`setup.sh`) — and
  the key is exported **only at paste time** (`codexGatewayKeyPrefix`, keyed on
  the override's presence) by `launchAgent`, `pasteDeferredLaunch`,
  `prepareTerminal` and `rehydrateTerminalSurface`, so it is never in argv, a
  stored terminal `command`, `config.toml` or `settings.local.json`. A Codex →
  Claude handoff builds a plain Claude command in a fresh pane (no Codex
  setting survives); Claude → Codex still clears the `ANTHROPIC_*` block. Off by
  default. Resume by id is provider-checked: on 0.166 it *errors* on a
  mismatch, on 0.167 it opens a read-only `🔒` notice (the startup-prompt watch
  answers `n`, CROW-1425), and from 0.168 it exits to the shell (CROW-1521). So
  Crow resumes a thread only when it was recorded under the launch's provider:
  a Codex Manager whose stored thread wasn't launches a fresh TUI (#1409), and a
  `.work` / `.job` / `.review` restart picks an older same-provider thread in
  its worktree or starts fresh (CROW-1542). Toggling routing therefore makes
  the next restart open a fresh thread.
- **OTEL telemetry env** — `AgentLaunch.prepareAgentLaunchText` prepends the
  `OTEL_*` exporter vars, gated on `agent.kind == .claudeCode` (Codex has no OTLP
  equivalent).

These are the residual Claude-identity switches called out in
[ADR 0014](adr/0014-pluggable-coding-agent-adapter.md).

### Rename passthrough

Every harness except Antigravity overrides `sessionRenameSlashCommand` to return
`"/rename <name>\n"`,
sent after a Crow rename so the agent's own session title stays in sync
(CROW-629). The protocol default is `nil` so a *future* harness can't inherit a
spurious `/rename` paste.

**Delivery is gated on the RC badge for non-Manager sessions**, which is why
CROW-1001 changed behaviour here as a side effect. `agentRenameTargets` sends to
command-bearing terminals for a Manager, but for work / job / review sessions it
falls through to `remoteControlRenameTargets` — i.e. `remoteControlActiveTerminals`.
While Codex's `supportsRemoteControl` was `false` its worker terminals never
entered that set, so a renamed Codex work session forwarded **nothing**, despite
this row reading ✅ and `OpenAICodexAgent.sessionRenameSlashCommand` returning a
real command. With the flag `true` (and `remoteControlEnabled` on) the paste now
lands, making the ✅ true for Codex workers rather than only for its Manager. The
same gate still applies to Cursor / OpenCode / Grok, and only ever targets
agent-launched terminals — `remoteControlActiveTerminals` is populated in
`launchAgent`, so a plain Shell tab can't receive a `/rename` paste.

## Antigravity (Tier-2 / experimental)

Google Antigravity's CLI (binary **`agy`**) is the terminal surface of Google's
agent-first dev platform (IDE + CLI + SDK, launched with Gemini 3). Crow drives
it through the same `CodingAgent` protocol as the others — its adapter
(`CrowAntigravity`) is structurally a **near-clone of `CrowCursor`**: hooks feed
lifecycle events (JSON on stdin, JSON verdict on stdout) so the
`HookConfigWriter`/`StateSignalSource` pair does real work; per-worktree
`.agents/hooks.json` with the session UUID baked in (per-session scope, not
`cwd`); remote control is native session-scoped `--remote-control` on interactive
launches (CROW-1428 — [Remote control](#remote-control)); `.review` dispatches the inlined
`crow-review-pr` SKILL body via `-p` (#902), like Codex/Cursor/OpenCode — its
review clone's committed config (`.agents/`, its other names `.agent/`,
`_agents/` and `_agent/`, **and** the Gemini-derived `.gemini/` — #902 r7) is stripped at creation
(`prepareReviewClone`) **and on every launch path** (`prepareWorktreeForAgentLaunch`
— the one gate `launchAgent`, `pasteDeferredLaunch`, `createManagerTerminal`, the
`send` RPC, and handoff route through), so a hostile PR head's hooks/MCP servers
can't fire when `agy` loads the clone. The launch-path strip is load-bearing, not
redundant: no trust gate stands behind it (`agy` 1.4.6 has a per-folder trust prompt —
not inherited from a trusted dev root — but the review's first-launch `-p` never shows it;
CROW-1428), and a warm `crowd` restart or `crow
send "agy -c"` reopens the clone after the review skill's `gh pr checkout` may have
restored a committed layer from the head (#902 review r2/r3). CROW-960 re-strips
in the skill immediately after that checkout for the *current* session; this
launch-path strip remains the next-process backstop if the agent skips the step.
Because the strip is the *only* defense, it removes the whole plausibly-discovered
surface rather than the native dir alone — the same posture
`stripGrokConfigFromReviewClone` takes.
It ships **Tier-2** ([ADR 0015](adr/0015-harness-capability-tiers.md))
with honest, documented gaps (#860). **Review-approval posture is unverified**
(#902 end-to-end pass pending). `agy` review inherits `.job`'s launch shape, but
it deliberately does **not** get Auto mode (CROW-1427): the review clone is
attacker-controlled, and Auto's sandbox-exit reviewer would read the PR's own
text. So a review runs in the user's configured mode. Observed on `agy` 1.5.5:
`-p` in the default mode soft-denies **every** command that needs approval (even
`ls -la`) and exits 0. A first-launch review therefore does not stall, but it
cannot run `gh pr review` unless the user's own config allows it. Tracked in the
auto-permission pinned-gaps row below; re-check on the manual pass.
**Review-on-Antigravity is opt-in and experimental**: it is never a default — it
requires an explicit `crow agents set --review antigravity` (or Settings → Agents
→ Review = Antigravity) *and* `agy` on `PATH`. Two premises behind its only
defense remain unverified on v1.1.7 — the strip-list exhaustiveness and whether
`agy` re-reads config per-event (the in-session restore window). Both are pinned
below and the **manual pass that confirms them is a precondition for treating the
capability as production-ready**, not just for promoting Antigravity out of
Tier-2. Until then it ships as an experimental opt-in on a Tier-2 harness.

**Hooks are its single strongest point — but the schema is Antigravity's own,
not Claude's.** Verified against [`antigravity.google/docs/hooks`](https://antigravity.google/docs/hooks):
`hooks.json` is a map of **named groups** → event configs (`{"crow": {…}}`), not
Claude's `{"hooks": {Event: […]}}`. Tool events (`PostToolUse`) wrap handlers in
`{matcher:"*", hooks:[…]}`; invocation/`Stop` events list handlers directly under
the event key; there is **no `async` field**. Each hook command reads its stdin
event, forwards it to `crow hook-event`, then `printf '{}'`s the stdout verdict
itself (`crow hook-event` is observational) and exits 0 — so a Crow hook can
never block a tool or loop the agent. `Stop` carries `fullyIdle` +
`terminationReason` (`model_stop`/`max_steps_exceeded`/`error`) →
`AntigravitySignalSource` maps **any `Stop`** to `.done` (it does *not* gate on
`fullyIdle`/`terminationReason` — the pinned `AgentHookEvent` doesn't surface
those; refining on them is a version-pinned follow-up); `PreInvocation` →
working; `PostToolUse` → working-heartbeat. **`PreToolUse` is deliberately not
registered** — it demands a strict `{"decision":…}` stdout verdict and a
mis-shaped reply denies every tool call (cmux #5358), so — like Antigravity's own
bundled vibe-island plugin — Crow stays off it. **Consequence — named tool
activity is a Tier-2 gap:** on 1.4.6, `PostToolUse` stdin carried no tool name (only
`stepIdx`/`error`), and `toolCall.name` was on `PreToolUse` alone, so Crow could
signal "a tool ran, still working" but not *which* tool. `agy` 1.5.4 added
`hookEventName`, `cwd` and `toolCall.id` to every hook's stdin (CROW-1428), and
`PostToolUse` carries the tool's name in `toolCall.name` too (seen on 1.6.1 and
1.6.5, 2026-12-29, #2043). Crow's `hookToolName` (`EngineHookRPCHandlers`)
already reads that field, so a newer `agy` should show the tool's name with no
change here. A Crow terminal session on one hasn't been tried.
**Over ACP, a rejected or cancelled turn fired no `Stop`** (same probe). If a
terminal is the same, nothing tells Crow that such a turn ended there. That
hasn't been tried. Structured transports exist upstream too (see *ACP /
stream-json* below). Gaps: no dedicated "awaiting-input" event, and
headless `-p` historically drops stdout on a **non-TTY** — which doesn't bite
Crow because it launches `agy` inside a tmux PTY, so no shim is needed on the
`.job` `-p` path.

**ACP / stream-json — not adopted in November 2026 (CROW-1428), and planned since
2026-12-27 ([ADR 0050](adr/0050-terminal-only-agents-verdicts.md)).** The first
reason below no longer holds: the SDK runtime runs sessions without a terminal.
The rest of this note is the record of the earlier evaluation. The old gap
statements are false upstream. `agy` print mode has `--output-format
json|stream-json` (on 1.4.6). `--input-format stream-json` runs one turn per
NDJSON stdin message in one conversation (1.1.15), and `finished_reason` was
added in 1.4.11. `agy acp` is an Agent Client Protocol server over stdio
(1.5.0, sessions fixed in 1.5.1/1.5.4). It is absent on the installed 1.4.6,
which falls through to the root help. These would close FRs #119/#597/#31. Crow
didn't use them, for three reasons:
- **It would be a second drive path.** Crow drives every harness as an
  interactive TUI in a tmux PTY ([ADR 0001](adr/0001-tmux-only-terminal-backend.md)).
  The operator watches and types into that pane, and `crow send`, readiness,
  scrollback and the web terminal all assume it. An ACP or stream-json
  session has no TUI, so Crow would need a headless runner, its own
  rendering, permission routing (ACP's `session/request_permission`) and
  lifecycle, for one Tier-2 harness. There is precedent: #829 scoped
  Cursor's `-p --output-format stream-json`, and the adapter shipped
  without it. Cursor's `-p` runs in the tmux pane like every other launch.
- **Hooks already carry the signals Crow needs.** Working, done and tool
  heartbeat come through hooks. The structured channel would mostly duplicate
  them, not unlock a missing tier.
- **Version floor.** ACP needs `agy` ≥ 1.5.0, above what is installed here.

ADR 0050 is the decision this note asked for. It uses `agy acp`, not stream-json,
which can't take an approval from outside. The probe says go: see
[Antigravity over ACP](#antigravity-over-acp-probed-2026-12-29), where the version
floor is 1.6.1, not 1.5.0. Work sessions run on it since
[#2044](https://github.com/corveil/crow/issues/2044)
([Antigravity on the SDK runtime](#antigravity-on-the-sdk-runtime)). The rest of this
section is about the terminal.

**Self-host gap — not wired, and not permanent as this page used to say.** The
`agy` binary is **closed-source** and signs in with **Google Sign-In / GCP**, so
as Crow runs it, it uses Google's cloud models only (Gemini 3 Pro default, Claude
Sonnet 4.5). But `AGY_LLM_GATEWAY_URL` can send its model traffic to another
endpoint, in Gemini's format by default. On 1.6.1 and 1.6.5 that worked with a
scripted model on loopback, signed out (2026-12-29, #2043). A real self-hosted
model hasn't been tried.

**⚠️ Supply-chain note (the gate this adapter was built behind).** The
`google-antigravity` GitHub org was `is_verified: false` when this was written (via
`gh api orgs/google-antigravity`) and **is verified now** (2026-12-26, #1993). It
was created 2025-11-04, and is **not** one of
Google's canonical orgs (`google`, `google-gemini`); its `antigravity-cli` repo
is README-only (no source, no license) — a community mirror/tracker. Crow's
`findBinary()`/`fallbackCandidates` are therefore **never** wired to that org's
release binaries: resolution is PATH-first (picking up whatever the **official**
`antigravity.google` installer placed), with only conservative standard-bin
fallbacks (`/opt/homebrew/bin/agy`, `/usr/local/bin/agy`, `~/.local/bin/agy`,
`~/.antigravity/bin/agy`). Off-`PATH` `agy` ⇒ silently unregistered (ADR 0014),
the safe default. **The exact official install path must be confirmed before
Antigravity is promoted out of Tier-2.**

## Muse Code (Tier-2 / experimental)

Meta Muse Code's CLI (binary **`muse`**) is the terminal surface of Meta's
coding agent, built on Muse Spark 1.2. Crow drives it through the same
`CodingAgent` protocol as the others — its adapter (`CrowMuse`) is structurally
a **near-clone of `CrowGrok`**: hooks feed lifecycle events so the
`HookConfigWriter`/`StateSignalSource` pair does real work; per-worktree
`.muse/hooks.json` with the session UUID baked in; remote control faked via
`crow send`; `.job`/`.review` dispatch via `muse exec --prompt-file` then
`muse resume`; `.review` uses the inlined `crow-review-pr` SKILL body. It ships
**Tier-2** ([ADR 0015](adr/0015-harness-capability-tiers.md)) with honest,
documented gaps (#1033).

**Bounded auto-permission is `--disable-approval`.** Official permissions
docs: that flag skips approval prompts and **keeps the OS sandbox**. `--yolo`
disables approval *and* the sandbox *and* trusts the workspace; `--disable-sandbox`
lifts filesystem confinement. Crow never emits either. `--trust-workspace` is a
separate per-launch trust seed (Cursor `--trust` analogue), applied on `.work` /
`.job` / Manager and **withheld from `.review`**.

**Review is strip-not-trust.** The clone is an attacker-controlled `gh` checkout.
Withholding `--trust-workspace` means project skills, rules, and hooks do not
load. Project **memory** under `.agents/memory/` is injected even in an
untrusted workspace, so `stripMuseConfigFromReviewClone` removes `.muse/` **and**
`.agents/` at creation (`prepareReviewClone`) **and on every launch path**
(`prepareWorktreeForAgentLaunch`).

**Subagent worktree fan-out is a Crow risk, not a flag we pass.**
`--subagent-worktree-isolation` makes Muse create its own git worktrees per
child, outside Crow's session tree. Crow does **not** emit the flag. Default
is children share the lead's workspace. A user who enables isolation in
`~/.config/muse/settings.json` can still leak worktrees — documented
**wire-worthy** follow-up if a disable/isolate path appears.

**Self-host gap — not wired, and not permanent as this page used to say.** The
`muse` binary is **closed-source** and signs in with **Meta browser sign-in or
`META_API_KEY`**, so as Crow runs it, it uses Meta's cloud models only (default
`muse-spark-1.2`). But its settings take a `base_url` for another endpoint, and
its protocol has a state for one that needs no credential (Meta's SDK and docs,
read 2026-12-26, #1994). Which other models work is not known.

**⚠️ Supply-chain / probe note.** Crow never installs `muse`. Resolution is
PATH-first (picking up whatever the official `https://dev.meta.ai/install.sh`
installer placed at `~/.local/bin/muse`), plus conservative standard-bin
fallbacks. A bare `muse` is identity-probed because the name collides with the
Muse Sequencer. This adapter was wired against official docs dated 2026-08-14,
**not** a local `muse --help` — the installer is Meta-auth-gated. Every flag
is a version-pinned re-check target; confirm against a real binary before
promoting Muse out of Tier-2.

## Handoff between harnesses

`crow handoff-agent --session <UUID> --agent <claude-code|cursor|codex|opencode|grok|antigravity|muse>
[--note "…"]` switches a running session to a different harness. It preserves the
Crow session identity, worktree, branch, ticket, and links; it does **not**
transfer chat history ([ADR 0011](adr/0011-agent-handoff-preserves-session-not-chat.md)).
A handoff to a harness whose binary isn't on `PATH` throws
`AgentHandoffError.agentNotRegistered` — since #879 such a harness is registered
as *known-but-unavailable* and kept out of the launchable `agents` map (the web
handoff menu shows it as a disabled row rather than offering it), so
`handoffAgent`'s registry lookup — which precedes its binary check — misses it.
`agentBinaryMissing` is the narrower case where the harness *was* available but
its binary later vanished. Either way, the binary-gating from
[ADR 0015](adr/0015-harness-capability-tiers.md) surfaces here.

## Version-pinned reasons — re-check targets

Several gaps are pinned to a specific upstream version. Each is a standing
**re-check target**: when the harness ships a new release, confirm the reason
still holds and update this page + [ADR 0015](adr/0015-harness-capability-tiers.md).
This list is the seed for a follow-up capability audit — now performed in
[`agent-harness-gap-audit.md`](agent-harness-gap-audit.md) ([#828](https://github.com/corveil/crow/issues/828)),
which re-checks these pins **and** the capability gaps in ADR 0015's Decision list
against current upstream CLIs.

> **Frozen 2026-12-10.** Rows that cover only the terminal runtime are no
> longer re-check targets. They stay as the record of their last check, and
> one is corrected only when it is wrong (the Claude outside-read row below,
> #1673). New rows, and new tickets, are for the SDK path only: the Claude
> Agent SDK and Claude Code changes that reach SDK sessions, checked against
> [ADR 0035](adr/0035-sdk-runtime-for-claude-sessions.md)'s contract. The list
> an audit follows is in
> [ADR 0015](adr/0015-harness-capability-tiers.md#terminal-tier-frozen-2026-12-10).

| Reason | Pin | Source | Last verified |
|---|---|---|---|
| Codex honors `async: true` (below the pin it *skips* the entry, breaking state detection) | Codex **≥ 0.148.0** (gate lives in `CodexVersionProbe.minimumAsyncHookVersion`) | `CodexVersionProbe` / `CodexHookConfigWriter.asyncEvents` | 2026-08-20 (CROW-1065) — **closed**. Upstream `discovery.rs` on `rust-v0.148.0` computes `runs_async = async && event != SessionEnd` (the "not supported yet" skip is gone). `0.148.0` shipped **stable** on 2026-08-18 (npm `latest` = `0.149.0` on 2026-08-20), so the gate now passes on real installs — earlier the reason held (2026-08-13, CROW-999) but `0.148.0` was still pre-release. Async **timing** is now resolved **by construction**: `PostToolUse` is the only async event and its sole mutation (`lastToolActivity`) is persistence-excluded + reader-less, while completion is owned by the sync `Stop` — so no straggler-after-`Stop` ordering is observable on the card (proof over all orderings; pinned by `lateAsyncPostToolUseAfterStopStaysDone`). A live 0.148.0+ TUI trace stays a nice-to-have human re-check. **CROW-1177 keeps this proof:** `Interrupt` is registered but **sync** (it mutates `activityState` → `.waiting`) |
| Codex `Interrupt` hook (abort path; must not look like `Stop`) | Codex **≥ 0.150.0** (`#40511`); executor coverage **0.152.0** (`#41432`). Official hooks docs still omit it | `CodexHookConfigWriter.allEvents` / `CodexSignalSource` | 2026-09-02 (CROW-1177) — **wired**. `Stop` = natural completion → `.done`; `Interrupt` = `TurnAborted` → `.waiting` (jobs/reviews stay open). Timeout written 3s (upstream clamp). No `async: true` (would reopen CROW-1065). Pre-0.150 ignores the unknown key (`HookEventsToml` has no `deny_unknown_fields`). **Re-verified 2026-10-27 (CROW-1344) on codex 0.163.0, with `instant_interrupt` default-on since 0.162.0:** Esc gives `Interrupt` and no `Stop`. `crow send` while working is a **steer**, not abort-then-submit: `UserPromptSubmit` inside the same turn, no `Interrupt`, and one `Stop` at the real end (live TUI trace plus `turn.rs`; the same `!needs_follow_up` Stop gate is in the `rust-v0.164.0` source). No gate needed |
| Codex Auto-review reviewer on `.review` (`-c approval_policy=on-request -c approvals_reviewer=auto_review -c sandbox_mode=workspace-write`) | codex-cli **0.166.0** (gate `CodexVersionProbe.minimumAutoReviewVersion`; `ApprovalsReviewer` in `protocol/src/config_types.rs` takes `auto_review` with `guardian_subagent` as an alias; `routes_approval_policy_to_guardian` needs `OnRequest`/`Granular`) | `OpenAICodexAgent.autoReviewConfigOverrides` / `shouldStripCodexReviewClone` | 2026-11-11 (CROW-1406) — **wired**. Source read at `rust-v0.166.0` plus a private-tmux probe (`/status` = "Workspace (Approve for me)", fresh and `resume --last`, over a persisted `never`/`user`/`danger-full-access` user config). Two startup screens remain on a review clone: folder trust (once per clone dir) and "Hooks need review" for Crow's own per-session `.codex/hooks.json` once the folder is trusted. Re-check whether a Codex release adds a way past folder trust that does not load project config. Re-check that `--approve-for-me` still expands to these three keys, and whether the minimum can drop below 0.166.0 |
| Codex `config.toml` hook key renamed `codex_hooks` → `hooks` | Codex **v0.139.0+** | `CodexHookConfigWriter.installGlobalTomlConfig` | 2026-07-24 |
| Codex startup prompts: `check_for_update_on_startup=false` hides the update screen; the model-migration screen has no key, so the pane watch answers *Use existing model* by its exact bottom rows | codex-cli **0.166.0** (`rust-v0.166.0`: `updates.rs`, `app/startup_prompts.rs`, `model_migration.rs`) | `CodexStartupNotices` / `CodexStartupPromptWatcher` / `setup.sh` `launch_codex` | 2026-11-25 (CROW-1521, codex-cli **0.172.0**: labels, hint and update suppression unchanged, inline, TUI workspace on; first verified 2026-11-05, CROW-1410). Re-check on each bump: the option labels, the `enter/esc confirm` hint, and whether a generic `notice.*` hide key has appeared (then prefer it to the watch) |
| Codex 0.167 cross-provider resume: `resume --last` (and by id) opens another provider's thread read-only behind a `🔒` notice; the pane watch answers `n` (start fresh) by the notice's footer + title | codex-cli **0.167.0** (openai/codex#58202, `chatwidget/provider_error.rs`); reproduced on **0.167.1** | `CodexStartupNotices` (`providerNoticeTitles`, footer) / `CodexStartupPromptWatcher` | 2026-11-25 (CROW-1521) — **regressed on ≥ 0.168.0**: the notice no longer appears. Routing on fails from 0.168.0 ("Cannot change this thread's model provider"), routing off from 0.169.0 (`modelProviderNotConfigured`); Codex exits 0 to the shell (`ConfigManager::load_for_resume`). The watch still covers 0.167.x. ≥ 0.168 is covered by the provider gate: since CROW-1542 `.work` / `.job` / `.review` restarts resume by id under the same gate as the Manager (CROW-1409) and no longer run `--last`. First verified 2026-11-11 (CROW-1425). Re-check on each bump: the three titles, the `c continue in new chat · n start fresh · esc other chats` hint and that `n` still starts fresh without Enter, and that the by-id provider gate still keeps Crow's launches off the notice (the watch is the backstop) |
| Codex reuses Claude's hook engine (`ClaudeHooksEngine`, byte-compatible schemas) | verified against **codex 0.123.0** | `CodexSignalSource` | 2026-07-24 |
| Claude background-recap subagent must not elevate state | Claude Code **≥ 2.1.108** (`awaySummaryEnabled`) | `ClaudeHookSignalSource` | 2026-07-24 |
| Claude auto-mode extra-workdir Read prompt could stall unattended sessions; no honest pre-answer. **Removed upstream in 2.1.339** | Claude Code **2.1.257–2.1.338** (`permissions.blockReadsOutsideWorkingDirectories` is a *block*, not a skip, and still blocks on 2.1.339) | `ClaudeLaunchArgs` | **2026-12-10 ([#1673](https://github.com/corveil/crow/issues/1673)) — closed upstream.** The 2.1.339 changelog: *"Removed auto mode's one-time question before its first read outside the working directories; `permissions.blockReadsOutsideWorkingDirectories` still blocks such reads."* Read from the changelog, not probed live: the terminal tier is frozen. The block-setting stall and CROW-1527's launch warning (end of this cell) still apply. Earlier record: 2026-09-02 (CROW-1176) — changelog-specified for `--permission-mode auto`. Working dirs = launch cwd + `--add-dir` + `permissions.additionalDirectories`. Crow worktree / review clone / Manager `{devRoot}` each have a different outside-set (sibling checkouts, `$TMPDIR`, `$HOME` for `gh` creds). No per-launch allow; `--dangerously-skip-permissions` / `bypassPermissions` would also drop the same-release Containment Escape rule (brittle-reject). `skipAutoPermissionPrompt` is a different notice. Installed probe binary was **2.1.232** (below the pin) so a live Crow-tmux PTY pass on ≥ 2.1.257 remains a human re-check. `--permission-prompts none` (2.1.259) is **not** that allow: it is deny-not-allow and print-mode only — declined CROW-1215 (next row). **Re-checked 2026-11-25 (CROW-1523) on 2.1.332** against 2.1.327's working-directory and `blockReadsOutsideWorkingDirectories` changes. A private-tmux PTY pass ran from a `.job` worktree, a review clone and the Manager `{devRoot}`, with hooks off. Under Crow's defaults, every outside Read (sibling checkout, `$TMPDIR`, `$HOME`), outside `cat`, `git -C <sibling>` and `$TMPDIR` Write was accepted: no ask, no deny. The prompt is **once per host**: the binary gates it on `~/.claude.json` `hasSeenAutoModeOutsideReadPrompt`, and its block choice persists `blockReadsOutsideWorkingDirectories: true` to `~/.claude/settings.json`. The first-time dialog wasn't redrawn live: the flag was already set here, and a fresh `CLAUDE_CONFIG_DIR` isn't signed in. With the block setting on, Read-tool calls outside are **denied** (the Manager's scaffolded `Read` allow doesn't help), and Bash naming an outside path gets an **ask** even over an allow rule. That is a stall for unattended sessions. Crow now warns at launch when the setting is on (`ClaudeOutsideReadsBlock`, `claudeOutsideReadsBlocked` notification, [#1527](https://github.com/corveil/crow/issues/1527)); it never changes it. Re-check if a release changes the one-time gate or the block choice, or if a Bash ask under the block setting becomes a denial |
| Claude `--permission-prompts none` is print-mode only — **declined** as a TUI stall close | Claude Code **≥ 2.1.259** (changelog: unattended headless hosts); CLI reference: "Set who answers permission prompts in print mode"; headless docs example `claude -p --permission-mode auto --permission-prompts none` | `ClaudeLaunchArgs` (deliberately omit) | 2026-09-09 (CROW-1215) — **declined**. Auto still classifies and Containment Escape still applies (not `--dangerously-skip-permissions`). Crow launches the interactive TUI in a tmux PTY (ADR 0001), not `-p`, so the flag cannot convert extra-workdir auto-mode Read stalls into denials. Manager deny-fail on `$HOME`/`$TMPDIR` Reads would be worse than a stall even if it became TUI-legal. Launch tests pin that no Claude path emits `--permission-prompts`. Re-check only if the flag becomes TUI-legal (interactive, no `-p`) *and* is documented as converting extra-workdir auto-mode Read prompts into denials without dropping Containment Escape — then evaluate for `.job` only, never Manager. The stall it was weighed against is gone since 2.1.339 (#1673); the decline stands |
| Claude auto mode behind an LLM gateway has no local-classifier fallback: a call the server-side check can't reach is asked about or denied | Claude Code **≥ 2.1.319** (changelog: `CLAUDE_CODE_AUTO_MODE_SERVER=0` keeps the built-in classifier; `=1` keeps the server check on even with `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS`; Bedrock / Vertex / Foundry unchanged) | `ClaudeLaunchArgs.gatewayEnvPrefix` / `setup.sh` `gateway_launch_prefix` | 2026-11-11 (CROW-1426) — **pinned `=1` on gateway launch lines**. Probed on **2.1.322** inside a Crow tmux `.work` pane behind `https://corveil.io`: the transcript shows a `serverClassifierRequest` id on every assistant turn and `reasonType: classifier` accepts on every tool call, with no ask or deny. Corveil forwards the check. Launch line only, never `settings.local.json`, so the operator's own `~/.claude/settings.json` `=0` still wins for a gateway that drops the check. The production Claude Manager (gateway via settings `env`, no prefix) is not pinned. Re-check if Corveil stops forwarding the check, if a release changes what `=1` / `=0` mean, or if `/status` reports the auto mode server as not reaching a gateway session. **2026-11-25 (CROW-1523): re-check pending fallback removal, last checked 2.1.332.** 2.1.327 only changed the notice to say an upcoming release removes the local-classifier fallback. Nothing through 2.1.332 removes it. Once it ships, an operator's `=0` presumably asks or denies instead of classifying locally, so re-probe `=0` then. 2.1.332 probe sessions behind Corveil still carried `serverClassifierRequest` ids and classifier accepts |
| **SDK path.** Agent SDK `askWhenAutoModeCannotCheck`: where auto mode's check *isn't available* (a gateway that drops it), the call goes to `canUseTool` with `autoModeUnchecked: true` instead of being refused. A check that fails or times out is still refused, and so are auto mode's deny rules | Agent SDK **≥ 0.3.339** (changelog; option and `autoModeUnchecked` read from the **0.3.348** `sdk.d.ts`). Crow bundles **0.3.357** since [#1930](https://github.com/corveil/crow/issues/1930) | `runnerQueryOptions` (`agent-runtime/runner-core.mjs`, deliberately not set) / `bridge.mjs` `canUseTool` | **2026-12-16 ([#1760](https://github.com/corveil/crow/issues/1760)) — known, not wired: it would never fire.** Crow's transcripts on the operator's host for 14 days (Claude Code 2.1.336–2.1.347, 874 transcripts, terminal and SDK sessions behind Corveil) hold **38,270** classifier decisions and **5** `reasonCode: classifier:auto-mode:unavailable` refusals. None was a gateway that dropped the check. Each was a one-off "repeat the identical call once" gap (the owner of an artifact, the site of a Chrome tab, a Bash call reviewed without its leading `cd`), which the agent retried by itself. The ticket's "gateway hiccup" is a failed or timed-out check, which the option leaves refused. If it is ever wired, it is honest only like this: set it only on `.work` and Manager runners in Auto, never `.job` or `.review` (nobody answers the card), with a test that pins it off for those two. In the bridge, map `autoModeUnchecked` onto the request so the card says auto mode couldn't check the call (no `decisionReason` is promised). Also drop `accept_for_session`, because the SDK says an allow covers that call only. A Manager in Auto with nobody watching is no new stall: its other auto-mode asks already wait in the Inbox. Re-check if Corveil stops forwarding the check, if Crow supports a gateway that drops it, if the built-in classifier's removal (announced in 2.1.339) leaves an operator's `CLAUDE_CODE_AUTO_MODE_SERVER=0` with no check, or if transcripts show `classifier:auto-mode:unavailable` refusals that a retry doesn't clear |
| Cursor `PostToolUse` / `Notification` async timing unconfirmed | — (empirical) | `CursorSignalSource` | 2026-07-24 |
| Cursor interactive `--trust` (workspace-trust seed) — reverses the earlier headless-only omission; now emitted on **every** kind incl. `.review` | **min: Cursor CLI ≥ 2026.07.20** (changelog: interactive); verified `agent 2026.08.04` (`--help` drops "headless mode only"; pty run with no `--print` writes `.workspace-trusted` / `"trustMethod": "cli-flag"`) | `CursorLaunchArgs.trustSuffix` | 2026-08-10 (CROW-954) — emitted on every path. The `.review` carve-out is **removed**: `--force` was observed NOT to suppress the trust dialog (the CROW-890 "unverified" note, now settled), so the carve-out stranded unattended reviews on a prompt that gated nothing — review already runs `--force --approve-mcps`. Review clones are now defended by the launch-path `.cursor/` strip (`shouldStripCursorReviewClone`) instead. Pre-2026.07.20 CLI out of support; probed 2026.07.23 that the parser ignores a mode-gated flag (`--output-format json --version` exits 0), so older builds no-op `--trust` rather than reject. Re-probe if `--help` ever restores the headless-only qualifier |
| OpenCode "done" signal is `session.status {idle}`, not the deprecated `session.idle` | opencode **1.18.5** (probed; `session.status` present) | `OpenCodeHookConfigWriter` | 2026-08-13 (CROW-1000) — upstream publishes **both** at turn end (`session/status.ts` `set` → Status then Idle, 246 µs apart), so the plugin latches on the first `session.status` and drops the compat event; older builds keep the `session.idle` fallback. `session.status` fires on every status write, not only on changes, so transitions are deduped per `sessionID`. ⚠️ Probed via headless `opencode run`, **not** the interactive TUI — the TUI pass is the open human re-check, as is a build ≥ **1.18.16** (the version the ticket cites for the deprecation docs). Re-probe if upstream stops emitting `session.idle` (fallback becomes dead code) or adds a fourth `SessionStatus` type |
| OpenCode subagent child sessions carry no parent link on `session.status`/`session.idle` — only `session.created`'s `info.parentID` does | opencode **1.18.5** (child idle measured 1.9 s before parent finish) | `OpenCodeHookConfigWriter` | 2026-08-20 (CROW-1082) — plugin records every child id from `session.created` and drops that id's status/idle so only the **root** session moves the card; a child no longer emits `SessionStart` either. Scoped to premature `.done`; child tool hooks still map to working (parent is working). Re-probe if upstream stops populating `info.parentID` on `session.created`, or starts stamping a parent id onto `session.status`/`session.idle` (the guard could then key off that directly). **Inverted on OpenCode 2 ≥ 2.3.0:** the parent now finishes *before* its background children, which the next row covers |
| OpenCode 2 background subagents: a root's `session.execution.succeeded` is not done while a subagent runs; `experimental.idle` lists the outstanding work | opencode **2.3.0** (#63382, behaviour change); `experimental.idle` since **2.2.1** (#59437), `codemode` kind **2.3.1**, `video` kind and automations **2.4.0** (#63666, #65296); source re-read at **v2.4.1**; automation tool removal live-probed at **v2.4.2** (CROW-1526) | `OpenCodeHookConfigWriter.pluginSourceV2` | 2026-11-19 (CROW-1464). A root ending emits `Stop` only when the current execution's `experimental.idle` report lists no non-shell work, or (no report, or a `failed`/`interrupted` ending) no tracked child session is running. Shells never hold, mirroring upstream's TUI. Re-checked 2026-11-25 at **v2.4.1** (CROW-1522). **`video` holds**, like `image`. It is finite: `video-generation.ts` gives up 2h after submission. A restart re-tracks a running job (`restart.ts` `recoverVideoJob`), and its notice wakes the session. Upstream's TUI "done" holds on none of `image`/`video`/`codemode`, only on running direct children, so TUI parity would also drop the `image`/`codemode` holds and let a job complete before its outputs exist. Crow keeps the shell-only exclusion, which is about work that never ends. **Automations:** an automation's `{ subagent }` run is a `ses_aut_*` child that reports to no one, so child tracking now skips it (it could hold a failed or interrupted root ending forever). A `prompt` automation that wakes a root after `Stop` shows as a new turn and a new `Stop`. On a `.job` that is unattended work after `.completed`, so automations are off for `.job`/`.review`. No per-launch lever exists: `OPENCODE_CONFIG_CONTENT` is read by the shared background server, so it is a no-op or leaks to every session. **Wired 2026-11-26 (CROW-1526), verified on a live v2.4.2 server** (scratch `HOME`/`XDG_*`, own port, no model turns): the per-project plugin removes every tool whose `options.namespace` is `automation` via `ctx.tool.transform`, unless `crow get-session` (now carrying `kind`) answers `work` or `manager`. Live: `.job`/`.review` worktrees list none of the five `automation_*` tools, a `.work` worktree of the same project keeps all five, and the removal holds when a repo `opencode.json`, `opencode.jsonc` or `.opencode/opencode.jsonc` sets `"automations": true` and config reloads. Code Mode reads the same registry (`tool.ts` `snapshot`), so `tools.automation.*` goes too. The removal is registered before the lookup and lifted with `ctx.tool.reload()`, so no turn sees the tools while the kind is unknown, and a failed lookup keeps them off. The rejected alternative, a Crow-owned `.opencode/opencode.jsonc` with `"automations": false`, would also gate the scheduler, but live precedence is `.opencode/opencode.jsonc` > `.opencode/opencode.json` > root `opencode.jsonc` > root `opencode.json`, so Crow would have to overwrite a file a repo can track (and a review PR can restore). Not gated: the scheduler and the server's `automation.*` routes (config-only), and the `/automation` command (the V2 command editor has no `remove`; without the tools it cannot create anything). Re-check if `experimental.idle` is renamed or loses the experimental prefix (the fallback keeps it fail-closed meanwhile), if `SessionIdleBackground` gains another long-lived kind, if the video deadline is lifted, if `Automation.isRunSession` changes its `ses_aut_` prefix, if upstream adds a foreground-subagent option back, or if the automation tools leave the `automation` namespace or `ctx.tool.transform`/`reload` change. A live 2.3.x/2.4.x TUI probe of the event order is still open |
| Antigravity flags (`agy` hooks events, `-p` non-TTY stdout, `-c`/`--conversation` resume) | `agy` **1.4.6** (`agy --help` re-probed; changelog read to **1.5.5**) — root flags now also include `--remote-control`, `--mode accept-edits\|auto\|plan`, `--output-format text\|json\|stream-json`, `--input-format`, `--json-schema`, `--print-timeout`, `--sandbox`, `--effort`; subcommands add `remote-control`, `plugin`, `mic-serve`; `acp` only from 1.5.0 | `AntigravityAgent` / `AntigravityHookConfigWriter` | 2026-11-11 (CROW-1428) — `-p`, `-c`, `--conversation` unchanged. Re-probe on upgrade |
| Antigravity session-scoped Remote Control (`--remote-control`) | `agy` **≥ 1.2.6** (flag), **1.1.19** free-port fix, **1.3.3** ADC exits with an error; probed live on **1.4.6** — two concurrent panes, distinct connections, `paste-buffer` still drives, ADC → exit 2 | `AntigravityLaunchArgs.remoteControlSuffix` | 2026-11-11 (CROW-1428) — wired on interactive launches behind the `AGY_ADC_AUTH` shell guard. Re-check if a `--name`-style label appears (then label with the session name) or ADC gains RC support (then drop the guard). The `agy remote-control start` OS service stays unwired (machine-global) |
| Antigravity structured-stdout / ACP (would promote toward first-class parity) | `--output-format json\|stream-json` + `--input-format stream-json` present on **1.4.6**; `finished_reason` **1.4.11**; `agy acp` **1.5.0** (fixes 1.5.1/1.5.4) — upstream FRs **#119/#597/#31** landed | `AntigravitySignalSource` | 2026-11-11 (CROW-1428) — evaluated, **not adopted**: a second, non-tmux drive path against ADR 0001 (Cursor's adapter likewise shipped without the stream-json #829 scoped). **Superseded 2026-12-27:** Crow has a runtime without tmux now, and [ADR 0050](adr/0050-terminal-only-agents-verdicts.md) plans `agy acp` on it. **2026-12-29 (#2043):** the probe says go, from **1.6.1** ([results](#antigravity-over-acp-probed-2026-12-29)) |
| Antigravity hook stdin `hookEventName` / `cwd` / `toolCall.id` | `agy` **1.5.4** (changelog); installed **1.4.6** — unverified | `AntigravitySignalSource` / `EngineHookRPCHandlers.hookToolName` | 2026-11-11 (CROW-1428) — not wired. `toolCall.id` pairs `PostToolUse`↔`PreToolUse`, but the tool *name* is still `PreToolUse`-only, which Crow doesn't register. **Corrected 2026-12-26 (#1993):** the hooks docs now show the tool's name on `PostToolUse` too. **2026-12-29 (#2043):** seen on 1.6.1 and 1.6.5, as `toolCall.name` |
| Antigravity folder-trust prompt on interactive launch | `agy` **1.4.6** — `Do you trust the contents of this project?` per folder (stored in `~/.gemini/antigravity-cli/settings.json` `trustedWorkspaces`; a trusted dev root does **not** cover a worktree below it); `-p` runs in an untrusted folder without it | none — Crow seeds no Antigravity trust | 2026-11-11 (CROW-1428) — found on this pass, not fixed. A fresh `.work` pane and the `-c` resume of a `.job`/`.review` open on this prompt (attended: the operator answers; unattended `-c` resume: stalls). Seeding trust for review clones would be wrong (they are attacker-controlled); a work-worktree seed would need its own ticket |
| Antigravity bounded auto-permission: Auto agent mode via `--settings '{"agentMode":"auto"}'`, **not** `--mode auto`. `--mode` is applied before sign-in and silently falls back to `default` (log `auto mode is unavailable`; `-p`: `not available for this account`). `--settings` lands after sign-in and beats a persisted `agentMode`. An undecided sandbox-exit review soft-denies under `-p` (exit 0) and waits on a TUI card interactively. `.review` is excluded | **min: `agy` ≥ 1.3.5** (Auto mode); probed **1.5.5** in a private tmux server. Default mode under `-p` soft-denies every command | `AntigravityLaunchArgs.autoPermissionSuffix`, `AntigravityAgent.autoLaunchCommand` (`.review` guard) | 2026-11-11 (CROW-1427) — **wired**. Switch to `--mode auto` once it survives startup (`SetCycleMode called: auto` with no `unavailable` line). Re-check `.review` only if a sandbox-exit review can be kept from reading PR text |
| Antigravity official-installer provenance (supply-chain gate) unconfirmed | `google-antigravity` org `is_verified: false`; pin `antigravity.google` | `AntigravityAgent.fallbackCandidates` | 2026-07-26. **2026-12-26 (#1993):** the org is verified now. The exact install path is still unconfirmed |
| Antigravity review-clone strip list exhaustiveness: is any project-scope config `agy` reads **outside** `.agents/`, `.agent/`, `_agents/`, `_agent/` and `.gemini/` still uncovered? | `agy` **v1.1.7**; user-scope MCP is `<$GEMINI_CONFIG_HOME or ~/.gemini/config>/mcp_config.json` (`AntigravityMCPConfigWriter`, CROW-1207). `AntigravityLaunchArgs` notes approval posture is governed by `settings.json` modes | `stripAntigravityConfigFromReviewClone` | 2026-09-07 (CROW-1207) — the user-scope writer confirms official docs: global MCP is `mcp_config.json` under `GEMINI_CONFIG_HOME` (default `~/.gemini/config`), not a project file Crow writes. 2026-12-29: Google's [customization discovery page](https://antigravity.google/docs/customization-discovery/) names `.agents/`, `.agent/`, `_agents/` and `_agent/`, and a `.gemini/config.json` that can add another folder's `.agents/`. It looks from the start folder up to the repository root, never below. The strip removes all five (a project `.agents/mcp_config.json` or `.gemini/settings.json` could carry `mcpServers`/`always-proceed`). So the question remains "is the strip **list exhaustive**" — confirm no other project-scope surface on the manual pass before promoting out of Tier-2 |
| Antigravity hook re-read timing: does `agy` read `.agents/hooks.json` **once at process start**, or per-event? | `agy` **v1.1.7** — unverified; assumed start-only | `prepareWorktreeForAgentLaunch` (launch-time strip) + `crow-review-pr` Step 1 re-strip (CROW-960) | 2026-08-28 (CROW-960) — the launch-time strip still mitigates a hook restored *between* launches. The review skill (and the re-review prompt) now re-strips immediately after `gh pr checkout`, which closes the mid-session restore for the current process **if the agent follows Step 1**. If `agy` re-reads per-event, the remaining window is checkout→`crow review restrip` (the daemon-side strip since CROW-1492), not checkout→session-end. Confirm re-read timing on the manual pass before promoting out of Tier-2 |
| **Entire Grok flag set** — hooks event names, `-p`/`--single`, `--prompt-file`, positional `[PROMPT]`, `-c`/`-r`, `--allow`/`--deny`, `--permission-mode`, `--trust`, `/rename` | grok **1.0.5** (2026-08-27); originally `xai-org/grok-build` **@ 2026-07-25** (periodic mirror of xAI's monorepo, **PRs closed** → churn likely) | `GrokAgent` / `GrokLaunchArgs` / `GrokHookConfigWriter` / `GrokSignalSource` | 2026-08-27 (CROW-1144) — `--help` on 1.0.5: positional = interactive seed; `-p`/`--prompt-file` = single-turn headless. Re-probe the positional-vs-headless split on each bump · **Re-probed 2026-12-02 (CROW-1572)** on Grok Build **2.0.7 `[unified]`** (`agent-host-2.0.7`, built from 1.0.98's commit `11c359439e88`) and legacy **1.0.98**, each with an isolated `HOME`/`GROK_HOME` in a private tmux server: the top-level `--help` flag list is identical between them, and every flag Crow uses is still there with the same meaning — positional `[PROMPT]` is *"Initial prompt for the interactive session"* (headless only *"where no terminal can show the UI"*), `-p`/`--single`, `--prompt-file`, `--prompt-json`, `-c` (last session for the cwd), `-r [ID or title]`, `--allow`, `--deny`, `--always-approve`, `--permission-mode` (`default, acceptEdits, auto, dontAsk, bypassPermissions, plan`). `--resume=-1`, `-f`, `--plan`, `--yolo`, `--trust` and `--sandbox` parse too. All nine hook event names Crow registers load from `.grok/hooks/crow.json` (`grok inspect --json`), and `/rename` is still a built-in. **One behavior change:** a bare TUI now opens in Auto-review (next-but-four row), so `GrokVersionProbe` pins `--permission-mode default` on 2.x. `grok acp` is **not** a listed subcommand on 2.0.7 macOS (`grok acp --help` prints the top-level help); the ACP server is `grok agent stdio` / `serve`, as before — recorded, not wired |
| Grok session-log layout + directory-name encoding — `<$GROK_HOME or ~/.grok>/sessions/<url-encoded-cwd>/<uuid>/chat_history.jsonl`, dir name = abs cwd percent-encoded over the RFC 3986 **unreserved** set (`/`→`%2F`, dashes preserved — *not* `NON_ALPHANUMERIC`, which would escape them) | `xai-org/grok-build` (same closed upstream mirror → churn likely); layout captured on a real tree in **#1090 (2026-08-21)** | `GrokAgent.logSources` / `GrokSessionDir` / `GrokHome` · `BackfillScanner.reconstructGrok` | 2026-08-24 (CROW-1098) — a mismatched encoding silently collects nothing (never misattributes); re-confirm the dash-preserving scheme on a Grok version bump · 2026-12-02 (CROW-1572): 2.0.7's bundled sessions guide documents the same `~/.grok/sessions/<encoded-cwd>/<session-id>/chat_history.jsonl` layout (with `updates.jsonl`, `summary.json` beside it). New in that guide: when the encoded name exceeds 255 bytes, Grok uses *"a slug plus a hash"* and records the cwd in a `.cwd` file. `GrokSessionDir` doesn't know that form, so a worktree path over ~255 encoded bytes collects nothing (never misattributes). Not live-verified: a transcript needs a signed-in session · 2026-12-29 (#2040), run through `grok agent stdio`: 1.0.122 writes that layout and `LogSyncCollector.resolveFiles` finds it. **2.0.31 doesn't**: it writes `agent-host/sessions/<id>/session.sqlite`, and the collector finds nothing. The 2.x terminal UI wasn't run |
| Grok `grok` binary collides with community `superagent-ai/grok-cli` | **Identity probe** at registration (`grok --help`/`--version` vs grok-build flag markers) greys out the foreign `grok`; explicit `defaults.binaries.grok` pin bypasses it. Decision is pure `AgentDiscovery.evaluate`; probe markers (`--prompt-file`, `--prompt-json`, `--permission-mode`, `--always-approve`) are the same upstream flag set as the row above — re-verify together | `GrokAgent.identityMarkers` / `verifyBinaryIdentity` · `AgentDiscovery.evaluate` | 2026-07-26 (CROW-911) · 2026-12-02 (CROW-1572): all four markers are in `grok 2.0.7 [unified]` and `1.0.98` `--help`; none of Cursor's markers (`--approve-mcps`, `--trust`, `cursor_api_key`, `cursor_api_endpoint`) is, so the two probes stay disjoint. `identityMarkers` unchanged |
| Cursor's legacy `agent` alias collides with grok-build's `~/.grok/bin/agent` (fired in the field) | Prefer the unambiguous **`cursor-agent`** via a token-major PATH walk (order-independent), plus the same **identity probe** on a bare `agent` match. Markers (`--approve-mcps`, `--trust`, `CURSOR_API_KEY`, `CURSOR_API_ENDPOINT`) are the flags this adapter passes; since CROW-1571 Grok signals are checked first, so a Grok Build host is rejected with a switch-back reason (row below) — re-verify with `CursorLaunchArgs` on each Cursor CLI baseline bump. CROW-1058 then closed the two gaps that let it fire again: discovery **probes every** candidate instead of stopping at the first (so a genuine `cursor-agent` behind grok-build's `agent` still registers), and launch reads the **verified path** (`launchBinary()` / `VerifiedBinaries`) instead of re-walking PATH — with the unverified fallback narrowed to the unambiguous `cursor-agent`, never the alias | `CursorAgent.identityMarkers` / `verifyBinaryIdentity` · `BinaryTokenResolver` · `BinaryIdentityProbe` · `VerifiedBinaries` / `launchBinary()` | 2026-08-19 (CROW-1058) — Cursor CLI baseline `2026.08.04-aaa8809` |
| Cursor CLI switched to **Grok Build 2.0** ("unified" channel): `agent` / `cursor-agent` exec Grok's `agent-host`, which has no `--approve-mcps`; the pre-CROW-1571 probe rejected it but advised pinning it, which would launch Grok with Cursor's flags | **First-party** (Cursor CLI `2026.12.02-5c6ebdc` bundle, `src/agent-host-switch/*`, read statically): the switch links `~/.local/bin/{agent,grok,cursor-agent}` → `$GROK_HOME/bin/agent-host` → `../downloads/agent-host-<v>-<platform>`, records `<cursor config>/grok-switch.json`, accepts the host only if `--version` matches `^grok (\S+) \([^)]*\) \[unified\]$` (Team ID `5Y6N3AJ54S`), and prints "`agent` runs the Grok CLI; `cursor-agent update --channel cursor` switches back". A **background** switch (`grok-switch-background.json`) runs without the user asking when the server gate `cli_grok_host_background_switch` is open; it is skipped headless/CI and by `grok-switch-opt-out.json`. Feed `x.ai/cli/unified` was at **2.0.7**; **live** (PR #1577 review), a switched `cursor-agent` → `agent-host` 2.0.7 prints `grok 2.0.7 (11c359439e88, public 1.0.98) [unified]`, and its top-level `--help` lists `--prompt-file`, `--prompt-json`, `--permission-mode`, `--always-approve` (plus `GrokLaunchArgs`' `--deny`, `-c`/`--continue`) and none of `--trust`, `CURSOR_API_KEY`, `CURSOR_API_ENDPOINT`, `--approve-mcps`. Those strings do appear elsewhere in the binary. A leftover Cursor CLI `2026.12.01-2cce722` keeps all four Cursor markers and stays Cursor. Grok changelog (2.0.5, 2026-11-30) is the announcement. **Still open:** an end-to-end `GrokAgent` session on a 2.0 host | `CursorAgent.identityVerdict` / `grokBuildHelpMarkers` / `reportsGrokVersion` / `linksToGrokAgentHost` · `AgentDiscovery` (`unavailableFailedProbe(reason:)`) | 2026-12-02 (CROW-1571) — legacy baseline `cursor-agent 2026.10.22-27dcf5f` still Cursor |
| Grok Build 2.0 Remote Control (`/remote`) is **machine-global**, not session-scoped: **declined** | **Grok Build ≥ 2.0.5** (changelog), unified channel only (stable is 1.0.98); probed **2.0.7** (`x.ai/cli/unified`, sha256-verified) signed out, two TUIs in a private tmux server with isolated `HOME`/`GROK_HOME`, no pairing. No launch flag in `--help`. `/remote` = *"Control this machine from your other devices"*, a "This computer" panel labelled with the hostname, one window holds the tunnel ("Take over this computer"), and controllers use `AgentHostService` `ListSessions`/`AttachSession`/`CreateSession`. A failed signed-out *turn on* in one window wrote `$GROK_HOME/agent-host/remote-control-workspaces.json` listing **both** windows' worktrees. `paste-buffer` + Enter still drives the 2.0.7 composer | `GrokAgent.autoLaunchCommand` / `GrokLaunchArgs` (deliberately omit; `remoteControlEnabled` is ignored) | 2026-12-02 (CROW-1573) — **declined**, the same class as `codex remote-control` (CROW-1001). Needs a live check (signed-in login plus paired device): whether a phone-steered turn fires `.grok/hooks/crow.json`. Re-check if Grok ships a per-launch flag or setting that scopes RC to one process, takes a session label, and writes no enrollment state to `GROK_HOME` |
| Cursor `agent persist` (keep running after disconnect) is TTY-detach via a **second tmux server**, not a missing `--continue` and not native RC — **declined** | **min: Cursor CLI ≥ 2026.08.26** (changelog: Persistent sessions); probed `cursor-agent 2026.08.31-4057e58` (`agent persist --help` + bundled `./src/persistence/persistent-session.ts`). Persist is `tmux -L cursor-agent -f /dev/null`, `new-session -d` with `destroy-unattached off`; `/detach` is `tmux detach-client` and requires `CURSOR_AGENT_PERSIST_SESSION` + `$TMUX`. **If `$TMUX` is already set, persist forwards argv to a normal `agent` launch** — Crow always launches inside tmux (ADR 0001), so persist as a Crow launch command would never persist. `persist list`/`stop` are machine-global on that named server (names `cursor-<slug>-<hash>-<n>-<rand>`, not Crow UUIDs). `crow send` still needs an attached TUI. `crow recreate-terminal` keeps `--continue` | `CursorAgent.autoLaunchCommand` / `managerLaunchCommand` (deliberately omit `persist`) | 2026-09-02 (CROW-1175) — **declined**. Re-check only if persist starts *from inside* `$TMUX` without nesting, addresses sessions by an id Crow can scope, and stays paste-drivable while detached |
| Cursor `--auto-review` (Auto-review / Smart Auto run mode) — a classifier block ends in an approval card, and a persisted Run Everything overrides the flag — **declined** | Documented in [Run Modes](https://cursor.com/docs/agent/security/run-modes) + [permissions](https://cursor.com/docs/reference/permissions) (`autoRun`); delete-approval behavior **≥ 2026.10.08**; probed `cursor-agent 2026.10.22-27dcf5f` in a private tmux server. With `approvalMode: allowlist` (isolated `CURSOR_CONFIG_DIR`) the footer reads **Auto-review**, and the classifier blocked sibling `git worktree add`, `rm -rf build/*`, and `git push` to `main` onto a "Run this command?" card. A plain feature-branch push ran in a fresh session but was blocked later in a session whose context had primed the classifier. `crow list-sessions` (Unix socket) ran. `gh pr review` ran, but via the user's `Shell(gh)` allowlist, not the classifier. With the user's real config (`approvalMode: "unrestricted"`) the same `--auto-review` launch shows **Run Everything** (observed; the flag does not override the persisted mode). `<clone>/.cursor/permissions.json` is covered by the review-clone `.cursor/` strip | `CursorLaunchArgs.autoPermissionSuffix` (deliberately omit `--auto-review`) | 2026-10-27 (CROW-1345) — **declined**; `--force --approve-mcps` stays on every kind. Re-check only if a blocked call can end as a TUI *denial* (not an approval card) **and** the flag overrides a persisted `approvalMode` |
| Grok **`--permission-mode auto` now exists** — the #859 probe reported it absent; current docs show it *and* `--always-approve`. Crow Auto maps to `--always-approve` + `--deny` on `.work`/`.job` (CROW-1037): Grok's classifier `auto` still gates `gh pr create`, which is not Claude-equivalent. Reviews stay human-gated. Re-probe `--always-approve`/`--yolo` with the rest of the flag set | Grok mirror **@ 2026-07-25** | `GrokLaunchArgs.autoPermissionSuffix` | 2026-08-15 (CROW-1037; was 2026-07-26) · 2026-12-02 (CROW-1572, 2.0.7): `--always-approve` and `--deny` both exist and the bundled permissions guide says *"Deny always wins over allow and over always-approve"*, so Crow Auto stays `--always-approve` + `--deny`. `auto` is now productized as **Auto-review**: *"Work the safety check allows; other calls are blocked or escalated"*, and a block shows *"Auto-review can't approve this action on its own"* as an **approval card**. That stalls an unattended session the same way Cursor's `--auto-review` did (declined, CROW-1345), so it is not adopted. `--sandbox disabled` is never used |
| Grok positional `[PROMPT]` is the **interactive** seed; `--prompt-file`/`-p` are single-turn *headless* and a "turn" is a full agentic loop — so `.work` must not chain `; grok -c` behind `--prompt-file` | grok **1.0.5** (the 2026-07-25 probe claimed positional = headless; **false** on 1.0.5 `--help`) | `GrokLaunchArgs.interactiveSeedCommand` / `workSeedCommand` / `skills/crow-workspace/setup.sh` `launch_grok` | 2026-08-27 (CROW-1144) — re-probe positional vs `--prompt-file` on each grok bump; argv overflow still falls back to the headless chain at 128 KiB · 2026-12-02 (CROW-1572): unchanged on 2.0.7 / 1.0.98 `--help`; `-p` now also joins prompt words around it and reads bare stdin, which Crow doesn't use |
| Grok `Stop` / `Notification` fire on the transitions Crow's state machine needs — **confirm empirically** | — (empirical, #859) | `GrokSignalSource` | 2026-07-26 |
| Grok double-fire: only the **global** `~/.claude`/`~/.cursor` hook configs Grok also discovers (its compat scanning) firing alongside `.grok/hooks/crow.json` — dedup deferred (genuinely user-controlled config, no Crow session UUID, not RCE; unlike Codex's *Crow-written* global double-fire, which CROW-1060 closed by dropping the global writer — Crow can't delete configs the user owns). *Project* compat sources are handled: stripped on `.review` clones (`stripGrokConfigFromReviewClone`, RCE) and neutralized on `.work`/`.job` handoff + warm-adopt (`stripPriorCompatHooksForGrokHandoff` + session-own adopt write, #861 r9-r10). The Grok-**Manager** devRoot case stays a documented limitation (`writeManagerHookConfig`). | — (empirical, #859) | `GrokHookConfigWriter` / `SessionService` | 2026-07-27 · 2026-12-02 (CROW-1572, `grok inspect --json` on 2.0.7 and 1.0.98 with planted fake configs): global `~/.claude/settings.json` hooks **still load** (vendor `claude`, after folder trust), as before. Cursor's own flat entries in `~/.cursor/hooks.json` or `.cursor/hooks.json` (`version: 1`, lowercase `stop`) **don't run** by default: *"`[features] cursor_hook_entries` is off"*. Claude-shaped matcher groups in those files do run, which is the shape Crow's Cursor writer emits, so the handoff strip still matters. **No ancestor walk:** a `.claude/settings.local.json` one level above the git root was not loaded, and neither was it from a subdirectory launch. That answers the #861 r19 question for worktrees whose git root is the worktree. Grok has per-process kill switches (`GROK_CLAUDE_HOOKS_ENABLED=false`, `GROK_CURSOR_HOOKS_ENABLED=false`), but they would also turn off the user's own hooks, so Crow doesn't set them. No code change |
| Grok Build 2.x opens a bare interactive TUI in **Auto-review** (a classifier that runs what it judges safe), not ask. A user's Claude `defaultMode: bypassPermissions` or `[ui] permission_mode` can move it further. Crow's Auto-off `.work`, Auto-off `.job`, every `.review` (the resumed `-c` TUI where `gh pr review` waits for a human) and the Manager assumed a bare `grok` means ask, so on 2.x they carry `--permission-mode default`. The Auto-on exit-2 fallbacks relaunch in ask rather than bare. `/crow-workspace` `setup.sh` `launch_grok` does its own bounded `grok --version` check | Grok Build **≥ 2.0.0** (gate `GrokVersionProbe.minimumUnifiedVersion`; seen on 2.0.7 `[unified]`: bare TUI shows `Auto · auto-review`, `--permission-mode default` shows none). **Legacy 1.0.98 ships the same default** in its bundled guide (1.0.67 doesn't), but the CROW-1572 brief keeps 1.x on today's exact line, so a 1.0.9x user still gets Auto-review on Auto-off launches — follow-up | `GrokVersionProbe` / `GrokLaunchArgs.permissionSuffix` / `GrokAgent.pinAskPermissionMode` / `setup.sh` `grok_ask_mode_flag` | 2026-12-02 (CROW-1572) — fail-closed: no binary, timeout or unreadable banner keeps the 1.x line; probed once at `crowd` boot |
| **Entire Muse flag set** — `exec` / `--prompt-file` / `resume` / `--session-id` / `--disable-approval` / `--yolo` / `--disable-sandbox` / `--trust-workspace` / `--sandbox-network` / `--subagent-worktree-isolation` / hook event names | Official docs **2026-08-14** (https://dev.meta.ai/docs/muse-code/); **no local `muse --help`** (installer is Meta-auth-gated) | `MuseAgent` / `MuseLaunchArgs` / `MuseHookConfigWriter` / `MuseSignalSource` | 2026-08-14 (#1033) — **needs-eval** against a real binary before promoting out of Tier-2 |
| Muse `muse` binary collides with Muse Sequencer | **Identity probe** at registration (`muse --help`/`--version` vs Muse Code flag markers) greys out a foreign `muse`; explicit `defaults.binaries.muse` pin bypasses it | `MuseAgent.identityMarkers` / `verifyBinaryIdentity` | 2026-08-14 (#1033) |
| Muse hook JSON schema is unverified (event *names* documented; on-disk shape is a Claude-compatible guess) | Official extending docs 2026-08-14 list events + `muse hooks trust <key>` but not the file format | `MuseHookConfigWriter` | 2026-08-14 — **needs-eval**; a rejected shape would break launch, so a git-tracked / user-owned `.muse/hooks.json` is left untouched. **2026-12-26 (#1994):** Meta's hooks page now documents the format, and it matches what Crow writes. It says there is no `muse hooks` command. Read, not run |
| Muse `muse hooks trust <key>` vs `--trust-workspace`: does workspace trust *run* project hooks, or only *load* them? | Official docs 2026-08-14: trust-workspace "loads" skills/rules/hooks; user/project hooks "must" be trusted by key | `MuseHookConfigWriter` / `MuseLaunchArgs.trustSuffix` | 2026-08-14 — **needs-eval**; state detection may stay dark until confirmed. **2026-12-26 (#1994):** Meta's hooks page says `--trust-workspace` is enough to run them. Read, not run |
| Muse session-log layout + cwd-attribution key — `<${XDG_DATA_HOME:-~/.local/share}/muse>/sessions/<YYYY>/<MM>/<DD>/<id>/session.jsonl`, cwd on the line-1 `runtime.session.metadata` record at `payload.record.workspace_root` | Meta dev cookbook (store path, read 2026-08-24) + `superbasedapp/observer` `internal/adapter/muse/doc.go` (the `workspace_root` key, 2026-08-06); **no live `session.jsonl`** verified (installer Meta-auth-gated) | `MuseAgent.logSources` / `MuseHome` · `TranscriptHeadReader.absorb` · `BackfillScanner.reconstructMuse` | 2026-08-24 (CROW-1106) — **operator opted to wire against 3rd-party evidence** rather than wait for the #1099 gate; a wrong key/path silently collects nothing (never misattributes). Confirm `workspace_root` (and the `subagent/` child-session shape) on a real journal when Muse becomes installable |
| Muse `muse resume` without a session id is workspace-scoped most-recent (the exec-then-resume heuristic) | Official docs: `muse resume` opens the interactive UI; `muse exec --session-id` is the headless continue; `/resume --last` is a slash command | `MuseLaunchArgs.resumeTUICommand` | 2026-08-14 — **needs-eval**; `--session-id` capture is **wire-worthy** if bare `resume` is not last-session |
| Muse `--subagent-worktree-isolation` creates git worktrees outside Crow's session tree | Official extending docs 2026-08-14; Crow never passes the flag; a user `settings.json` opt-in still can | `MuseLaunchArgs` (deliberately omitted) | 2026-08-14 — **wire-worthy** if a disable/isolate path appears; default is children share the lead workspace |
| Muse review-clone strip list exhaustiveness: is any project-scope config `muse` reads **outside** `.muse/` + `.agents/` still uncovered? | Official docs: project hooks `.muse/hooks.json`; skills `.agents/skills` + `.claude/skills` + `.codex/skills` (skills load only after trust); memory `.agents/memory/` (loads **even untrusted**). User-scope MCP is `~/.config/muse/settings.json` `mcp_servers` (`MuseMCPConfigWriter`, CROW-1209) — not a project file Crow writes | `stripMuseConfigFromReviewClone` | 2026-09-08 (CROW-1209) — official Extending docs put MCP only in the user settings file. The strip still removes `.muse/` **and** `.agents/` (hooks + untrusted-load memory). Confirm no other untrusted-read surface before promoting out of Tier-2 |
| Muse user-scope MCP schema (`mcp_servers` in `settings.json`) | Official docs **2026-09-08** (https://ai.developer.meta.com/docs/muse-code/extending + configuration); **no local `muse --help`** (installer is Meta-auth-gated). `transport`: `stdio` (`command`/`args`/`env`) or `streamable_http` (`url`/`headers`); `mode` default `required` (Crow writes `optional`); file must set `"schema_version": 1` | `MuseMCPConfigWriter` / `MuseHome.configHome` | 2026-09-08 (CROW-1209) — schema confirmed against current docs, not a live binary. **2026-12-26 (#1994):** both happened. `mcpServers` is the current key, with `mcp_servers` accepted as the older spelling, and a project `.mcp.json` loads in a trusted workspace. Read, not run |
| **SDK path.** Crow's ACP client speaks protocol version 1 only | ACP schema `v2.0.0-beta.9` (2026-12-22); no agent Crow plans to run on ACP answers version 2 | [ADR 0050](adr/0050-terminal-only-agents-verdicts.md), decision 2 | 2026-12-27 (#1995), from the ACP registry's own probe. Look again when version 2 is stable and Grok Build or Antigravity speaks it |
| **SDK path.** Grok Build's ACP server doesn't advertise `systemPrompt`, so Crow's brief would go in the vendor field `_meta.rules`; and Crow's log sync can't find 2.x transcripts | Grok Build **1.0.122** and **2.0.31** (run) | [Grok Build over ACP](#grok-build-over-acp-probed-2026-12-29); #2041, #2042 | 2026-12-29 (#2040). Look again on each version bump: if `initialize` lists `sessionCapabilities.systemPrompt`, use that instead |
| **SDK path.** Antigravity's ACP server doesn't advertise `sessionCapabilities.systemPrompt`, so Crow's brief would go in the vendor field `_meta.antigravity.systemPrompt.append`. Nothing on the wire says that a turn it started itself has ended | `agy` **1.6.1** and **1.6.5** (run) | [Antigravity over ACP](#antigravity-over-acp-probed-2026-12-29) | 2026-12-29 (#2043). Look again on each version bump: if `initialize` lists `sessionCapabilities.systemPrompt`, use that instead |
| **SDK path.** OpenCode needs a database of Crow's own: on a shared one, its background service runs a turn twice | OpenCode **2.6.7** (run); [anomalyco/opencode#51213](https://github.com/anomalyco/opencode/issues/51213) | ADR 0050, decision 5; #2036 | 2026-12-27: still open. When it is fixed, sharing the user's database and sign-in becomes possible |
| **SDK path.** OpenCode's `opencode_worktree_create` and `opencode_worktree_remove` ask under `edit`, not their own names, so a deny rule by name matches nothing | OpenCode **2.7.0** (run; [anomalyco/opencode#77044](https://github.com/anomalyco/opencode/pull/77044)) for `create`, already so on 2.6.7 for `remove` | `REMOVED_TOOLS` (`agent-runtime/opencode-bridge.mjs`), which the plugin takes away | 2026-12-30 (#2085) — **wired**. No other tool in `DENIED_ACTIONS` sets a `permission` in 2.7.0's source. On each release, look for `permission:` in `packages/core/src/tool/plugin/` and run `opencode-live.test.mjs` |
| **SDK path.** Meta hasn't said whether another app may drive Muse Code on a person's own subscription | [meta-models/muse-code-sdk#167](https://github.com/meta-models/muse-code-sdk/issues/167) | ADR 0050, decision 1; #2045 | 2026-12-29: open, no reply. The runner is a [no for now](#muse-code-no-for-now-2026-12-29) |
| **SDK path.** Cursor became Grok Build on 2026-11-30, and its terminal agent moved into the `grok` CLI | Vendor's announcement; the old CLI still ships as `2026.12.23`, with no end date found | ADR 0050, decision 1; #2047 | 2026-12-26 (#1991) |
