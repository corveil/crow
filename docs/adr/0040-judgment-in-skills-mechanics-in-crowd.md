# 0040 — Judgment in skills, mechanics in crowd

- **Status:** Accepted; amended by [0044](./0044-session-skills-plugin.md) (Codex sessions, and every other session, get a few of the skills)
- **Date:** 2026-12-20
- **Deciders:** @dhilgaertner

## Context

Crow's work lives in two places. The bundled skills (`skills/<name>/SKILL.md` with their helper scripts) tell an agent how to diagnose an observation, triage proposals, cascade an epic, review a PR, brief the backlog, and review and test a release. `crowd` holds the state and does the watching: sessions, links, the board, jobs, auto-merge and auto-rebase.

Two directions pulled against each other. An early-December planning meeting asked to lock Crow's advancements into Crow itself rather than leave them as loose skills. A mid-December one asked for the opposite: distill the work into a stack of skills that runs left to right through the SDLC, so the stack can be evaluated and moved in the right direction ([#1808](https://github.com/corveil/crow/issues/1808)). The Crow future triage (2026-12-20) recorded the conflict and proposed a split by kind.

The CI queue had already shown the split in practice. `/crow-ci-queue` ran ten session PRs overnight through `ci:full` one at a time. Afterwards every turn it spent turned out to be a fixed response to a watcher event, and about 30 of them only re-armed the watcher. None needed a model. The queue moved into a `crowd` controller ([#1787](https://github.com/corveil/crow/issues/1787), [#1794](https://github.com/corveil/crow/issues/1794)). `crow start-work` ([#1803](https://github.com/corveil/crow/issues/1803)) then did the same for `/crow-workspace` on one ticket URL: parsing the URL, fetching the ticket, the slug, `setup.sh` and its known retries run in `crowd` as code, and drift tests hold the prompt it renders to the skill's templates.

The skills also could not leave Crow. The scaffolder (`Scaffolder.scaffold`) was the only way they reached an agent, and they relied on it three ways: `{{…}}` placeholders it filled in, `.claude/skills/<name>/` paths it created, and permissions it wrote ([#1814](https://github.com/corveil/crow/issues/1814)). So the stack could not be installed, versioned or evaluated as one unit.

## Decision

**Judgment goes in skills; mechanics go in crowd.**

- **A skill** holds work that needs a model's judgment: reading code, a ticket or a thread, weighing evidence, writing for a person, deciding what a note asks for. Skills are portable and evaluated. A deterministic step inside a skill stays a helper script next to it ([#127](https://github.com/corveil/crow/issues/127)), called the same way every time.
- **`crowd`** holds state, watching, leasing, retries and schedules: anything that runs the same fixed steps for every event, or that must survive the agent's session. When a skill's loop turns out to be only that, it moves into `crowd`, as the CI queue did. The operator's decisions in such a loop become buttons and settings, not prompts.
- **New work** starts by asking which kind it is. A feature with both halves gets both: a skill for the judgment, a `crowd` controller or `crow` verb for the mechanics, and the skill calls the verb.

**The skills ship as one Claude Code plugin, the `corveil-stack`,** from this repo's marketplace (`.claude-plugin/marketplace.json`, `"source": "./"`). Crow still scaffolds the same files into `{devRoot}/.claude/skills/`; that stays its runtime path, and a Crow dev root should not also install the plugin. For one file to serve both installs:

- **The plugin is defined by its marketplace entry** (`"strict": false`), with no `.claude-plugin/plugin.json`. A `plugin.json` at the repo root makes `claude plugin validate --strict .` fail on the repo's own `CLAUDE.md`, which a plugin doesn't load. The entry carries no `version`, so an installed plugin follows the repo's commits. The repo-root `settings.json` is Crow's allowlist template, not a plugin component, and Claude Code does not read it as one.
- **No `{{…}}` placeholder.** The static footer names Claude Code, and Crow's scaffold still rewrites `via Claude Code` to the session's agent. The review policy blocks carry Crow's default text between `<!-- crow:… -->` markers (`SkillRegion`), which Crow replaces with the workspace's policy.
- **Paths through `${CLAUDE_SKILL_DIR}`.** A skill names its own files as `${CLAUDE_SKILL_DIR}/…` and a sibling's as `${CLAUDE_SKILL_DIR}/../<name>/…`. Claude Code substitutes the variable when it loads a skill. Crow's scaffold writes the old `.claude/skills/<name>/…` paths instead (`SkillDirectory`), so its permission allowlist still matches and the other harnesses read real paths.
- **A description is a trigger, not a slash command.** Plugin skills are namespaced (`corveil-stack:crow-triage`), and trigger phrases let the skills combine. The Manager context names the skills in one sentence instead of one line each, which amends [ADR 0032](./0032-slim-manager-context-on-demand-cli-reference.md).
- **A skill that needs `crowd` says so and stops** when `crow` can't reach it.

`scripts/check-workspace-custom-instructions.sh` enforces the five rules above, and `SkillDirectoryTests`, `ReviewVerdictPolicyTests` and `AttributionSkillTests` pin what Crow writes.

## Consequences

**Easier.** The stack installs anywhere Claude Code runs, with one line, and can be evaluated as one unit against a no-skill baseline ([#1822](https://github.com/corveil/crow/issues/1822)). Where new work goes is a question with an answer. Loops that never needed a model stop costing model turns.

**Harder.** A skill's text has to read correctly with nothing filled in, so each Crow-specific rendering needs a default in the file and a marker or variable around it. Two homes means a feature with both halves is designed twice: the skill and the `crowd` contract it calls.

**Live with.** Plugin users get a permission prompt for each helper script until a separate change pre-approves them. A plugin install outside Crow is mostly a reader's copy today: most skills stop at once without `crowd`. The skills still exist twice in this repo (`skills/` and `Resources/*.template`), now checked byte for byte. Codex got no skills until [0044](./0044-session-skills-plugin.md).

## Alternatives considered

- **Everything in `crowd`.** Locks judgment into Swift, where it can't be evaluated or improved without a release, and loses the skills' portability.
- **Everything in skills.** Keeps paying a model to re-arm watchers and replay fixed tables, as the CI queue did.
- **A `plugin.json` at the repo root.** Fails `--strict` validation on the repo's `CLAUDE.md`. Moving that file to `.claude/CLAUDE.md` would fix it, but would also move the repo guide every contributor and other harness reads.
- **A plugin rooted in a subdirectory, with the skills linked into it.** Splits the skills from `skills/`, where Crow's dev builds read them.
- **Leave the `{{…}}` placeholders, with a written fallback next to each.** A plugin user would still read raw placeholders, and the review's grading guidance has no short fallback.

## References

- Tickets: [#1814](https://github.com/corveil/crow/issues/1814) (this change), [#1808](https://github.com/corveil/crow/issues/1808) (the epic), [#1787](https://github.com/corveil/crow/issues/1787) and [#1794](https://github.com/corveil/crow/issues/1794) (the CI queue into `crowd`), [#1803](https://github.com/corveil/crow/issues/1803) (start-work in `crowd`), [#1822](https://github.com/corveil/crow/issues/1822) (evals)
- Related ADRs: [0032](./0032-slim-manager-context-on-demand-cli-reference.md) (amended: its one-line-per-skill rule)
- Code: `.claude-plugin/marketplace.json`, `Packages/CrowCore/Sources/CrowCore/SkillDirectory.swift`, `Packages/CrowCore/Sources/CrowCore/SkillRegion.swift`, `Packages/CrowEngine/Sources/CrowEngine/Scaffolder.swift` (`renderSkill`), `scripts/check-workspace-custom-instructions.sh`
