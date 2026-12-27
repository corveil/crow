# 0004 — Manager session launches in auto-permission mode by default

- **Status:** Accepted
- **Date:** 2026-05-25
- **Deciders:** Crow maintainers

## Context

The Manager session is the orchestration tab inside Crow. Its job is to run `crow` subcommands, fetch ticket data via `gh` / `glab`, manipulate worktrees with `git`, and spawn worker sessions. In a typical Manager run, it issues dozens of these calls in quick succession.

Claude Code's default permission model prompts the user before each shell command. For a worker session doing user-facing work, that's the right default — the user is the one driving the task and a prompt is a useful checkpoint. For the Manager, it makes the experience unusable: every `crow list-sessions`, every `gh issue view`, every `git worktree add` would block on a prompt.

A purely permission-allowlist approach was tried first. It works for the most common commands but does not generalize — the long tail of `crow` subcommands, `gh api`, `git -C`, and ad-hoc one-liners is too broad to enumerate, and missing rules silently fall back to a prompt.

## Decision

The Manager terminal is launched with `--permission-mode auto` by default. This is governed by `AppConfig.managerAutoPermissionMode`, which defaults to `true`. Worker sessions and any terminal spawned via `crow new-terminal` do **not** get `--permission-mode auto` — they use Claude Code's default mode.

The trust scope is explicit: only the Manager. The user can disable Manager auto-permission via the config field if their threat model requires it.

> **Amendment (2026-09-02, CROW-1176):** `--permission-mode auto` is no longer
> stall-free. Claude Code ≥ 2.1.257 prompts once before the first file Read
> outside the working directories. Crow still launches the Manager with auto
> and does **not** emit `--dangerously-skip-permissions` or a blanket
> `--add-dir` to skip that prompt — that would be the too-permissive fake
> [ADR 0015](./0015-harness-capability-tiers.md) rejects, and bypass would
> also drop the same-release Containment Escape rule. The Manager cwd is
> `{devRoot}`, so workspace worktrees under it are inside the working set;
> `$HOME` / `$TMPDIR` Reads can still stall. Live state:
> [capability matrix Auto-permission](../agent-harness-matrix.md#auto-permission).
> **[Corrected 2026-12-10, #1673: Claude Code 2.1.339 removed this prompt, so
> the stall applied to 2.1.257 through 2.1.338 only.]**
>
> **Amendment (2026-09-09, CROW-1215):** `--permission-prompts none` (≥ 2.1.259)
> is CROW-1176's deny-not-allow sibling and was **declined**. It is print-mode
> only (`claude -p`); Crow's Manager is an interactive TUI in a tmux PTY.
> Even if it became TUI-legal, applying it on the Manager would deny extra-
> workdir Reads (`$HOME` / `$TMPDIR`) that today only stall — worse than a
> hang for orchestration. Do not emit it here.
>
> **Amendment (2026-12-20, crow#1806, [ADR 0041](./0041-deterministic-dispatch-primary-manager-not-a-target.md)):**
> with the experimental `deterministicDispatch.enabled` on, URL dispatches
> (board, Scratch, MCP `start_work`, `crow:auto` / `crow:explore`) run
> `crow start-work` in `crowd` and never reach the primary Manager; a failure
> goes to a fresh workspace-tagged Manager. Spawning work sessions is then no
> longer part of why the primary runs in auto mode. With the flag off, nothing
> here changes.
>
> **Amendment (2026-12-26, crow#1988, [ADR 0048](./0048-one-new-box-and-one-path-for-ticket-links.md)):**
> the flag is gone and that is the only path.

## Consequences

**Easier:**

- The Manager can orchestrate without per-call friction. Workflows that issue many `crow` / `gh` / `git` calls finish in the time it takes them to run, not the time it takes the user to click "Allow."
- Trust boundary is clear — exactly one tab gets the elevated mode, and it's the one running on a curated `CLAUDE.md` with curated allowlists.

**Harder / accepted:**

- Anything the Manager Claude decides to run, runs. The Manager is implicitly trusted; we accept this as the cost of automation.
- Adding new automation behavior to the Manager requires re-confirming that no command in the workflow is destructive without intent. Manager-context guidance in `CLAUDE.md` (e.g. "use single-clean invocations for ticket fetches") is now load-bearing for both ergonomics *and* safety.

## Alternatives considered

- **Global auto-permission for every session.** Rejected — too broad; a worker session doing actual user-facing work should still prompt.
- **Per-command allowlist only.** Rejected — tried first; the long tail of subcommands and one-liners falls through to prompts and breaks orchestration.
- **Confirm-once-per-session interactive mode.** Rejected — the Manager runs unattended for long stretches; an interactive confirm at the start of every run is just a prompt with extra steps.

## References

- PRs: [#189](https://github.com/corveil/crow/pull/189) (introduce `managerAutoPermissionMode`, default `true`); CROW-1176 (auto no longer stall-free — extra-workdir Read prompt ≥ 2.1.257); CROW-1215 (`--permission-prompts none` declined — print-mode only)
- Code:
  - `Packages/CrowCore/Sources/CrowCore/Models/AppConfig.swift`
  - `Packages/CrowCore/Sources/CrowCore/AppState.swift`
  - `Packages/CrowCore/Sources/CrowCore/ClaudeLaunchArgs.swift`
  - `Sources/Crow/App/SessionService.swift`
- Tests:
  - `Packages/CrowCore/Tests/CrowCoreTests/ClaudeLaunchArgsTests.swift`
  - `Packages/CrowCore/Tests/CrowCoreTests/AppConfigTests.swift`
