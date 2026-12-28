# 0051 — An epic's cascade runs in a work session, and its tickets are its children

- **Status:** Accepted
- **Date:** 2026-12-28
- **Deciders:** @dhilgaertner

## Context

The board's **Cascade** opened a new Manager with `/crow-cascade-epic <url>` as its first message. That Manager then started a session per sub-ticket. So each epic cost a Manager, whose list is meant for the operator's own conversations, and the epic itself had no session: nothing in the sidebar said which ticket the Manager was for, and the board found it by its name.

The operator asked for one main session per epic with every ticket under it, and no Managers for this.

Two things tied the cascade to a Manager. Only a Manager loads the `crow-cascade-epic` skill ([ADR 0044](./0044-session-skills-plugin.md)). And only a Manager had the skill's commands pre-approved, in `{devRoot}/.claude/settings.local.json`, which a worktree doesn't read.

## Decision

**A cascade is a third way to start a ticket, beside work and explore. `crow start-work --cascade` makes a work session on the epic, and that session starts each sub-ticket's session as its child.**

- **The same path as any ticket link** ([ADR 0048](./0048-one-new-box-and-one-path-for-ticket-links.md)): `crowd` runs `start-work`, with the same names, worktree, fallback and log.
- **The session is marked** (`Session.isCascade`, `is_cascade`). The board finds it by that and by its ticket, and Crow never links a pull request to it by itself: a sub-ticket's pull request can name the epic, and its merge would complete the session early.
- **The prompt names the skill's file.** The skill stays a Manager's. A cascade session is told to read `{devRoot}/.claude/skills/crow-cascade-epic/SKILL.md`, so the other sessions don't pay for its description.
- **`setup.sh --cascade` writes the allow rules** for a cascade that goes well into the worktree's `.claude/settings.local.json`. They are narrower than a Manager's: named `crow` verbs instead of `crow *`, so `crow gateway get --reveal`, `crow send` and `crow delete-session` ask.
- **Its files are in `{devRoot}/crow-cascades/`, not under `.claude/`.** Claude Code treats `.claude` as a protected path and asks about each write there before it looks at the allow rules, so a rule for `.claude/cascades/` does nothing.
- **It reads only trusted people's comments**, on the epic and on each ticket, by the rule an unattended start already has. A session that acts without asking must not take a stranger's comment as part of its task.
- **Children come from `setup.sh`**, as before. `crow new-session` already records the session it runs in as the parent.
- **The skill refuses to run elsewhere.** In a Manager, `/crow-cascade-epic` starts the cascade session and stops.

## Consequences

- An epic is one row in the sidebar with its tickets below it, and Managers are left to the operator.
- The epic is assigned and moves to In Progress when its cascade starts, and the cascade session completes when the epic closes and no child is live.
- A cascade session has a worktree and a branch it doesn't use. Work sessions need one, and an exception would touch far more code than the folder costs.
- It starts in the work sessions' permission mode, not a Manager's: plan by default, then the mode you approve into. The allow rules carry it through the waves in that mode. The comment on each ticket asks, so it is posted last in its wave. Left unanswered, it holds up the next wave; `--no-comment` or auto mode avoids that. A `Part of #N` pull request opened before the comment counts only while its session exists.
- The GitLab rules name each host in `config.json` at the start. Claude Code ignores a `*` beside a trailing `:*`, and a lone `*` would match other programs. A host added later asks until the cascade session is made again.
- `gh api repos/*`, and `glab api` for those hosts, are pre-approved and can write as well as read. The comment filter is what keeps strangers' text away from it; the descriptions of the epic and its tickets still reach the session, as they do any other. Somebody with write access put each ticket in the epic.
- A setup that fails still opens a Manager, because that is what finishes a failed start. Its brief stops at starting the cascade.
- The children aren't `spawn-child` children, so they have no limit of five and send no notices. The cascade's own watcher waits for the merges.
- A cascade that an older Crow started in a Manager keeps running there.

## Alternatives considered

- **Put the skill in the session plugin.** Every session would pay for a description that almost none can use.
- **`spawn-child` per ticket.** It takes a task or a pull request, not a ticket: no ticket link, no board move, and a limit of five live children.
- **Move the waves into `crowd`.** Reading an epic's dependencies out of prose is a judgment ([ADR 0040](./0040-judgment-in-skills-mechanics-in-crowd.md)); the mechanical part is already `cascade.sh`.
- **Keep the Manager and only nest the tickets under it.** It leaves a Manager per epic, which is what the operator asked to end.

## References

- Related ADRs: [0040](./0040-judgment-in-skills-mechanics-in-crowd.md), [0044](./0044-session-skills-plugin.md), [0048](./0048-one-new-box-and-one-path-for-ticket-links.md)
- Code: `Packages/CrowEngine/Sources/CrowEngine/EpicCascade.swift`, `Packages/CrowEngine/Sources/CrowEngine/StartWorkRunner.swift`, `Packages/CrowEngine/Sources/CrowEngine/StartWorkPrompt.swift`, `skills/crow-workspace/setup.sh`, `skills/crow-cascade-epic/SKILL.md`
