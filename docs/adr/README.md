# Architecture Decision Records

Architectural Decision Records (ADRs) capture decisions that shaped Crow and the reasoning behind them. Each file is one decision. The *what* of a change lives in its PR description; the *why* lives here, where it can be grepped, diffed, and superseded.

## When to write an ADR

Write one when the decision will outlive the PR that implements it. Rules of thumb:

- It establishes a default, contract, or invariant other code relies on.
- It picks one of several reasonable approaches, and a new contributor (or agent) would want to know why.
- You'd be unhappy if someone re-litigated it six months later without finding your reasoning.
- It will be referenced from `CLAUDE.md`, `CONTRIBUTING.md`, or another ADR.

A PR description is enough for changes whose rationale doesn't outlive the diff (bug fixes, small refactors, UI tweaks).

## How to add one

1. Copy [`template.md`](./template.md) to `NNNN-kebab-case-title.md` using the next 4-digit sequence number (next free is shown in the index below).
2. Fill in `Status`, `Date`, `Deciders`, and the four body sections (`Context`, `Decision`, `Consequences`, `Alternatives considered`).
3. Link the PR(s) that implement(ed) the decision.
4. Add a row to the index in this file.

## How to supersede an ADR

Don't delete the old file. Update its `Status` to `Superseded by NNNN` and point to the replacement. The history is the point — a future reader needs to see what we used to do and why we changed.

## Status legend

| Status | Meaning |
|--------|---------|
| `Proposed` | Under discussion; not yet adopted. |
| `Accepted` | Active. Code reflects this decision. |
| `Superseded by NNNN` | Replaced by ADR `NNNN`. File is kept for history. |
| `Deprecated` | No longer applies; not yet replaced. |

## Index

| # | Title | Status | Date |
|---|-------|--------|------|
| 0001 | [tmux as the sole terminal backend](./0001-tmux-only-terminal-backend.md) | Accepted (amended by 0035) | 2026-05-25 |
| 0002 | [Unix-socket CLI ↔ app architecture](./0002-unix-socket-cli-architecture.md) | Accepted | 2026-05-25 |
| 0003 | [Worktree-per-task model](./0003-worktree-per-task-model.md) | Accepted | 2026-05-25 |
| 0004 | [Manager session launches in auto-permission mode by default](./0004-manager-auto-permission-mode.md) | Accepted (premise amended by 0041) | 2026-05-25 |
| 0005 | [TaskBackend and CodeBackend protocols](./0005-task-and-code-backend-protocols.md) | Accepted | 2026-06-07 |
| 0006 | [xterm.js terminal renderer (Intel support)](./0006-universal-macos-binary.md) | Accepted | 2026-07-01 |
| 0007 | [Swift CI runs on Linux, not macOS](./0007-linux-ci-swift.md) | Accepted | 2026-07-10 |
| 0008 | [AI-usage efficiency scorecard](./0008-ai-usage-efficiency-scorecard.md) | Accepted | 2026-07-10 |
| 0009 | [crowd is the sole authority; every UI is a pure client](./0009-crowd-sole-authority-clients-only.md) | Accepted | 2026-07-05 |
| 0010 | [Retire the macOS app; the web UI is the only client](./0010-retire-the-macos-app.md) | Accepted | 2026-07-07 |
| 0011 | [Mid-session agent handoff preserves Crow identity, not chat history](./0011-agent-handoff-preserves-session-not-chat.md) | Accepted | 2026-07-09 |
| 0012 | [Tests must never touch live application data](./0012-tests-never-touch-live-data.md) | Accepted | 2026-07-19 |
| 0013 | [Terminal scroll model: per-surface hybrid](./0013-terminal-scroll-model.md) | Accepted | 2026-07-23 |
| 0014 | [Pluggable `CodingAgent` adapter](./0014-pluggable-coding-agent-adapter.md) | Accepted | 2026-07-23 |
| 0015 | [Harness capability tiers & phased parity](./0015-harness-capability-tiers.md) | Accepted (terminal tier frozen 2026-12-10) | 2026-07-23 |
| 0016 | [Every user-mutable capability has a CLI path](./0016-cli-control-plane-parity.md) | Accepted (one row superseded by 0032) | 2026-07-27 |
| 0017 | [No blocking I/O on the MainActor: logging goes through `CrowLog`](./0017-non-blocking-logging.md) | Accepted | 2026-07-27 |
| 0018 | [The web client routes on the URL fragment (hash routing)](./0018-web-client-hash-routing.md) | Accepted | 2026-08-04 |
| 0019 | [MCP is a third client, not a mirror of the RPC surface](./0019-read-only-mcp-server.md) | Accepted | 2026-08-13 |
| 0020 | [Corveil is a first-class integration, not a manual gateway](./0020-first-class-corveil-integration.md) | Accepted | 2026-08-27 |
| 0021 | [Signed + notarized macOS CLI releases](./0021-signed-notarized-macos-releases.md) | Accepted | 2026-08-28 |
| 0022 | [Session grid cells are read-only capture-pane snapshots](./0022-session-grid-snapshots.md) | Superseded (grid retired, [crow#1857](https://github.com/corveil/crow/issues/1857)) | 2026-08-28 |
| 0023 | [Managed / design-partner workspaces default gateway binding + log-sync on](./0023-managed-workspace-defaults.md) | Accepted | 2026-09-01 |
| 0024 | [Crow.app ships crowd as a Tauri sidecar](./0024-tauri-sidecar-app.md) | Accepted | 2026-09-02 |
| 0025 | [Auto-download the corveil CLI from corveil-releases](./0025-auto-download-corveil-cli.md) | Accepted | 2026-09-10 |
| 0026 | [Native pre-ticket idea list (Scratch)](./0026-native-pre-ticket-idea-list.md) | Accepted | 2026-09-10 |
| 0027 | [TUI form-factor recording](./0027-tui-form-factor-recording.md) | Accepted | 2026-09-14 |
| 0028 | [Manager cold-start resume is by harness conversation id](./0028-manager-resume-by-id.md) | Accepted | 2026-09-21 |
| 0029 | [Scratch Ticket opens a Manager](./0029-scratch-ticket-opens-a-manager.md) | Accepted | 2026-09-22 |
| 0030 | [Codex routes through the workspace gateway, opt-in per gateway](./0030-codex-through-the-workspace-gateway.md) | Accepted | 2026-11-04 |
| 0031 | [Observations are diagnosed in Crow before they become tickets](./0031-observations-are-diagnosed-before-they-become-tickets.md) | Accepted (scoped by 0039) | 2026-11-09 |
| 0032 | [The Manager context is a slim core; the CLI reference loads on demand](./0032-slim-manager-context-on-demand-cli-reference.md) | Accepted (amended by 0040 and 0044) | 2026-11-11 |
| 0033 | [Crow chat on the Claude Agent SDK runs in a TypeScript sidecar that crowd supervises](./0033-agent-sdk-chat-typescript-sidecar.md) | Superseded in part by 0035 | 2026-11-25 |
| 0034 | [Terminals are bound to a tagged tmux window, not a window index](./0034-tagged-tmux-window-identity.md) | Accepted | 2026-12-01 |
| 0035 | [Claude sessions can run on Crow's SDK runtime instead of a tmux pane](./0035-sdk-runtime-for-claude-sessions.md) | Accepted | 2026-12-08 |
| 0036 | [Shared jobs: one definition both operators see, fired once per period](./0036-shared-jobs-fire-once-per-period.md) | Accepted | 2026-12-08 |
| 0037 | [Decision pages publish their items as data next to the page](./0037-decision-pages-publish-items-as-data.md) | Accepted | 2026-12-11 |
| 0038 | [Decisions made on a decision page are recorded in Corveil](./0038-decisions-recorded-in-corveil.md) | Accepted (amended by [0043](./0043-fewer-skills-one-owner-per-rule.md)) | 2026-12-11 |
| 0039 | [A thread needs no ticket, and a ticket still needs a diagnosis](./0039-a-thread-needs-no-ticket.md) | Accepted | 2026-12-20 |
| 0040 | [Judgment in skills, mechanics in crowd](./0040-judgment-in-skills-mechanics-in-crowd.md) | Accepted (amended by 0044) | 2026-12-20 |
| 0041 | [Deterministic dispatch: a ticket URL becomes a session in crowd, and the primary Manager is not a dispatch target](./0041-deterministic-dispatch-primary-manager-not-a-target.md) | Superseded in part by 0048 (the flag and the lock) | 2026-12-20 |
| 0042 | [Codex joins the SDK runtime through a per-session `codex app-server`](./0042-codex-on-the-sdk-runtime.md) | Accepted (amended by [crow#1875](https://github.com/corveil/crow/issues/1875)) | 2026-12-21 |
| 0043 | [Fewer skills: one owner per rule, and a shared reference for decision pages](./0043-fewer-skills-one-owner-per-rule.md) | Accepted | 2026-12-26 |
| 0044 | [Work, review and job sessions get their Crow skills from a plugin named at launch](./0044-session-skills-plugin.md) | Accepted | 2026-12-26 |
| 0045 | [One merge setting per PR, and Crow does the merging itself](./0045-one-merge-setting-per-pr.md) | Accepted | 2026-12-26 |
| 0046 | [One record per release, and a recipe for how each repo releases](./0046-one-record-per-release-and-a-recipe-per-repo.md) | Accepted | 2026-12-26 |
| 0047 | [One merge train per repo writes every `ci:full`, branch update and merge](./0047-one-merge-train-per-repo.md) | Accepted | 2026-12-26 |
| 0048 | [One New box starts anything, and a ticket link has one path](./0048-one-new-box-and-one-path-for-ticket-links.md) | Accepted | 2026-12-26 |
| 0049 | [A session is in one of four places, and crowd decides which](./0049-four-session-states.md) | Accepted | 2026-12-26 |
| 0050 | [The five terminal-only agents: four move to a runtime, and Grok Build replaces Cursor](./0050-terminal-only-agents-verdicts.md) | Accepted | 2026-12-27 |
| 0051 | [An epic's cascade runs in a work session, and its tickets are its children](./0051-an-epics-cascade-runs-in-a-work-session.md) | Accepted | 2026-12-28 |
| 0052 | [Speech is transcribed on the machine crowd runs on](./0052-dictation-is-transcribed-on-crowds-mac.md) | Accepted | 2026-12-29 |
| 0053 | [crowd sends Web Push itself, to devices that turn it on](./0053-web-push-from-crowd.md) | Accepted | 2026-12-29 |
| 0054 | [crowd posts an agent's last reply to a webhook, and the agent isn't told](./0054-webhooks-for-finished-sessions.md) | Accepted | 2026-12-29 |
| 0055 | [crowd finds your other Crows through Tailscale, and a public descriptor says which Crow answers](./0055-find-other-crows-on-tailscale.md) | Accepted | 2027-01-02 |
| 0056 | [An update is tried before it is kept, can always be undone, and is asked for from the machine itself](./0056-update-with-a-trial-and-a-way-back.md) | Accepted | 2027-01-02 |
