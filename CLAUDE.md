# Crow — repository guide

This is the source of Crow: the `crowd` daemon, the `crow` CLI, the web UI and the Tauri desktop shell. Crow manages AI coding sessions in git worktrees and drives them through a Manager agent. How to build, run and test it is in [`docs/development.md`](docs/development.md); contribution rules are in [`CONTRIBUTING.md`](CONTRIBUTING.md).

This file is for working **on** Crow. It is not the context Crow gives its own agents — see below.

## The Manager context is not this file

Crow scaffolds `{devRoot}/.claude/CLAUDE.md` on every launch, and every Crow session loads it on every turn, so it is kept small (CROW-1443, [ADR 0032](docs/adr/0032-slim-manager-context-on-demand-cli-reference.md)). Its sources, one set for dev builds and the app alike:

| Scaffolded to | Source |
|---|---|
| `{devRoot}/.claude/CLAUDE.md` | `Packages/CrowEngine/Sources/CrowEngine/Resources/ManagerContext/manager-context.md` (12KB cap, tested) |
| `{devRoot}/.claude/skills/crow-cli/SKILL.md` | `…/ManagerContext/crow-cli/SKILL.md` |
| `{devRoot}/.claude/skills/crow-cli/reference.md` | `…/ManagerContext/crow-cli/reference.md`, the per-verb CLI reference, read on demand |
| `{devRoot}/.claude/session-plugin/` | `Scaffolder.sessionSkillFiles()`: the few skills work, review and job sessions get ([ADR 0044](docs/adr/0044-session-skills-plugin.md)) |

The other bundled skills live in `skills/<name>/`, each with a twin in `Resources/<name>-SKILL.md.template` that release builds scaffold from (`make parity` checks the twins). The same `skills/` tree is also the `corveil-stack` Claude Code plugin (`.claude-plugin/marketplace.json`, [ADR 0040](docs/adr/0040-judgment-in-skills-mechanics-in-crowd.md)), so a `SKILL.md` must read correctly with nothing filled in: it names its own files as `${CLAUDE_SKILL_DIR}/…` and a sibling's as `${CLAUDE_SKILL_DIR}/../<name>/…` (Crow's scaffold turns both into `.claude/skills/<name>/…`), carries no `{{…}}` placeholder, and its `description:` names no slash command. `skills/crow-decision-pages/` is not a skill: it holds the steps every decision-page skill points to. Only a Manager finds `{devRoot}/.claude/skills/`; a session gets the skills in `SessionSkills.names`, so shared text names no other. Each rule has one owner that the other skills point to, and a retired skill leaves a stub in `commands/` and an entry in `Scaffolder.retiredSkills` ([ADR 0043](docs/adr/0043-fewer-skills-one-owner-per-rule.md)).

The prompts Crow types into a session on a review, a red check or a conflict are in `Packages/CrowEngine/Sources/CrowEngine/Resources/AgentPrompts/`. After editing any of this text, `evals/field/run.py run --arm origin/main --arm .` shows whether it still stops the failures real sessions had ([`docs/field-evals.md`](docs/field-evals.md)).

## Architecture Decision Records

Architectural decisions live in [`docs/adr/`](docs/adr/). Read [`docs/adr/README.md`](docs/adr/README.md) for the index, and copy [`docs/adr/template.md`](docs/adr/template.md) to start a new one. When superseding a decision, update the old ADR's `Status` field to `Superseded by NNNN` — don't delete it. The history is the point.

**Coding-agent harnesses:** Crow drives Claude Code, Cursor, Codex, OpenCode and others through the `CodingAgent` adapter. What each harness can (and can't) do — and why — lives in [`docs/agent-harness-matrix.md`](docs/agent-harness-matrix.md); the architecture is [ADR 0014](docs/adr/0014-pluggable-coding-agent-adapter.md) and the capability gaps are [ADR 0015](docs/adr/0015-harness-capability-tiers.md).

## Layout

- `Packages/`: the Swift packages. `CrowDaemon` is `crowd` (RPC server; web UI assets under `Sources/CrowDaemon/Resources/web`; the Agent SDK runtime sidecar's source under `agent-runtime/`, bundled into `Resources/agent-runtime` by `scripts/build-agent-runtime.sh`), `CrowCLI` is `crow`, `CrowEngine` is the headless session engine and the `Scaffolder`, `CrowUpdate` replaces a running `crowd` and can go back ([ADR 0056](docs/adr/0056-update-with-a-trial-and-a-way-back.md)), and `CrowClaude`, `CrowCodex`, `CrowCursor` and the rest are the per-harness adapters.
- `crow-desktop/`: the Tauri shell that runs `crowd` as a sidecar ([ADR 0024](docs/adr/0024-tauri-sidecar-app.md)).
- `skills/` and `Resources/*.template`: the bundled skills scaffolded into `{devRoot}/.claude/skills/`.
- `spikes/`, when one is open: throwaway spikes behind flags, deleted when their ADR is decided. None is open now: the Agent SDK chat spike ([ADR 0033](docs/adr/0033-agent-sdk-chat-typescript-sidecar.md)) became the SDK runtime ([`docs/agent-runtime.md`](docs/agent-runtime.md)) and was removed.
- `docs/`: user and developer docs. `docs/cli.md` is generated (`make docs`); `docs/cli-reference.md` is the hand-written guide.

## Adding or changing a `crow` verb

[ADR 0016](docs/adr/0016-cli-control-plane-parity.md) lists every file a new verb touches. `CLIDocsTests` enforces the doc rows:

- `make docs` regenerates `docs/cli.md`.
- `docs/cli-reference.md` needs a worked example in a fenced block.
- `Packages/CrowEngine/Sources/CrowEngine/Resources/ManagerContext/crow-cli/reference.md` needs the verb in a fenced block. That is how agents learn it exists.
- Add a verb to `manager-context.md` only if nearly every session needs it. That file is capped at 12KB.

## Testing

Run one package at a time: `bash scripts/swift-pkg.sh test <name>` (extra arguments such as `--filter` go to `swift test`; `build` works too). Don't use plain `swift test --package-path`: it gives each package its own build folder and compiles CrowCore and the rest again for every package you touch. Tests must never touch live data ([ADR 0012](docs/adr/0012-tests-never-touch-live-data.md)). `make parity` runs the source-level drift gates that CI runs.

## Concurrency Safety

The `crow` CLI is safe for concurrent use. Multiple `crow` commands can run simultaneously without race conditions:

- **Socket Server**: Each CLI connection is dispatched to GCD's global concurrent queue. Multiple connections are accepted and processed in parallel.
- **State Mutations**: All RPC handlers use `await MainActor.run { ... }`, serializing all AppState mutations on the main thread. This prevents data races even when multiple CLI commands arrive simultaneously.
- **Persistence**: `JSONStore` serializes disk writes with `NSLock` and coalesces them by sequence — but **only within a single instance**. Its in-memory `_data` and `writeSeq` are instance state, and every `mutate` rewrites the whole `StoreData`. **All writers must therefore share the one injected `JSONStore`** (owned by `SessionService`). Constructing a throwaway `JSONStore().mutate { … }` reads its own (possibly stale) disk snapshot, and its full-store write can silently clobber a record another writer just added (#728).
- **Git Operations**: Each `setup.sh` creates its own worktree at a unique path, its own session (unique UUID), and its own terminal. There are no shared resources between parallel workspace setups.
