# 0041 — Deterministic dispatch: a ticket URL becomes a session in crowd, and the primary Manager is not a dispatch target

- **Status:** Superseded in part by [0048](./0048-one-new-box-and-one-path-for-ticket-links.md): there is no flag, this is the only path, and the primary Manager isn't locked. The rest stands.
- **Date:** 2026-12-20
- **Deciders:** @dhilgaertner

## Context

Until epic [#1802](https://github.com/corveil/crow/issues/1802), every URL dispatch went through the primary Manager. The board's Start Working, Scratch **Work**, MCP `start_work` and the `crow:auto` / `crow:explore` watcher typed `/crow-workspace <url>` into its terminal, and an LLM ran the skill: it parsed the URL, picked the workspace, fetched the ticket, named the branch, wrote the prompt and called `setup.sh`. [ADR 0004](./0004-manager-auto-permission-mode.md) gives the Manager auto permission mode on that premise: it "spawns worker sessions" and issues dozens of `crow` / `gh` / `git` calls doing it, so a prompt on each would make it unusable.

That made the primary a bottleneck and a single point of failure for work it didn't need judgment for. A dispatch waited behind whatever the primary was doing, paid to rebuild its prompt cache when that had expired (CROW-1501 worked around it with a spare `auto-dispatch` Manager), and failed when its pane wasn't at an agent prompt. Each step of the skill's URL path is a fixed rule, and [ADR 0040](./0040-judgment-in-skills-mechanics-in-crowd.md) puts that kind of work in `crowd`.

The epic moved it in four steps. `crow start-work` ([#1803](https://github.com/corveil/crow/issues/1803)) runs the skill's URL path in `crowd` with no LLM, calling `setup.sh` as the skill does and retrying its known errors. An experimental flag ([#1804](https://github.com/corveil/crow/issues/1804)) sends every URL entry point through it. [#1805](https://github.com/corveil/crow/issues/1805) locks the primary Manager while the flag is on. This ADR records the whole decision, with what happens when `start-work` fails ([#1806](https://github.com/corveil/crow/issues/1806)).

## Decision

**While `deterministicDispatch.enabled` is on, a ticket URL becomes a work session in `crowd`, and the primary Manager is not a dispatch target.**

- **Every URL entry point runs `start-work`.** Board Start Working and Start Exploring (single and batch), Scratch **Work**, MCP `start_work` and the label watchers all go to one `DeterministicDispatcher`. It runs at most three at once, starts a URL already in flight only once, and writes one `crowd-automation.log` line per dispatch. Nothing is typed into any Manager.
- **A failure goes to a fresh Manager, never to the primary.** A failure is any error `start-work` returns, since the known errors are retried inside it. The dispatcher opens an extra Manager through `createManagerSession`, the `create-manager --prompt-file` path, with the brief passed on first launch. The brief holds the URL, the error JSON (`step`, `message`, `partial`), and an instruction to finish with `/crow-workspace`, passing `--session-id` when `partial.session_id` is set, so that session is finished rather than duplicated. The Manager is linked from the log line (`→ fallback Manager <id> (<name>)`), from the notification (keyed on its id) and from the ticket's board row.
- **A fallback Manager is tagged with the ticket's workspace.** That is the workspace `start-work` resolved (`partial.workspace`). If it resolved none, it is the workspace that claims the repo. If no workspace claims it, it is `defaults.managerWorkspace`. When none of the three resolves, no session is created: the failure goes on the ticket's Ticket board row (`list-tickets` → `dispatch_error`) and in a notification that says why.
- **A `resolve_names` failure gets no Manager.** It means the ticket already has a worktree, or another start is setting it up, and a Manager would only collide with it. It gets the row and the notification.
- **A missing clone is `start-work`'s to make, not a Manager's** (added 2026-12-26). A workspace claims repos by glob, so tickets are dispatched for repos this machine never cloned, and each of those opened a fallback Manager only to run `gh repo clone`. For a GitHub ticket with no clone, `start-work` first asks GitHub whether a clone here has the repo's old name, and uses it if so. Otherwise it clones the repo where exactly one workspace claims it. When it can't tell (the lookup fails, several workspaces claim the repo, something is at the destination) it makes nothing and fails, and the fallback Manager takes over. An automatic clone is reported as `cloned_path` in the result, the log line and the dispatch log.
- **`/crow-workspace` is a thin wrapper for one ticket URL.** It calls `crow start-work` and reports the result. On success it makes no `gh`, `glab` or `git` call of its own. On a failure it runs its full LLM flow, which a fallback Manager's brief asks for directly. Natural-language and multi-repo asks keep the full flow, with `setup.sh` doing the mechanical part. With several ticket URLs it runs one `start-work` per URL, in order (`/crow-batch-workspace` did this until [ADR 0043](./0043-fewer-skills-one-owner-per-rule.md)). The skill and the daemon now share one implementation of the URL path, so they can't drift apart.

**This amends ADR 0004's premise.** While the flag is on, the primary Manager no longer spawns work sessions for URL dispatches, so that is no longer the reason it runs in auto mode. It still runs in auto mode for what the operator asks of it directly. With the flag off, nothing changes: dispatch types into the primary as before.

## Consequences

- A board click, a label or an MCP call starts its session in seconds, with no model turn and no dependency on the primary's state or cache. Its result is a log line and a notification, not a Manager turn.
- The primary is free for the operator. A busy, compacting or exited primary no longer delays a dispatch.
- Setup failures are visible where the operator clicked. A row that fails says where setup stopped and links the Manager that is finishing it. Before #1806, a failed dispatch showed "Started ✓" and the only record was the log.
- A failure costs a Manager instead of a turn in the primary. Fallback Managers are extra Managers the operator closes when they're done. A `resolve_names` collision doesn't open one.
- An operator with no workspace that claims the repo and no `defaults.managerWorkspace` gets no fallback. Setting the default (`crow defaults set --manager-workspace NAME`) gives every unplaced ticket a fallback Manager.
- The failure note on the board lives in `crowd`'s memory. A restart clears it, and so does the next dispatch of the same URL.
- A failure notification reuses the Auto-Workspace Created event, so the operator's setting for that event covers both outcomes.
- `start-work`'s error JSON gains `partial.workspace` once step 2 has resolved it.
- A claimed GitHub repo's first ticket can take minutes longer, and puts a clone on disk nobody asked for by name. Nothing removes such clones. Starts that wait for another's clone give up their dispatch slot, so they don't hold up other repos.

## Alternatives considered

- **Fall back to the primary Manager on failure.** Rejected: it reintroduces the bottleneck for exactly the cases most likely to need a long LLM session, and #1805 locks the primary while the flag is on.
- **Fall back to an untagged Manager.** Rejected: every extra Manager needs a workspace (CROW-1386). Crow never guesses one, so an unplaceable ticket gets an error on its row instead.
- **A fallback Manager for every failure, `resolve_names` included.** Rejected: a Manager can't fix a ticket that already has a worktree, and it would race the session that's using it.
- **Clone without the rename check.** Rejected: GitHub redirects a renamed repo but its clone's `origin` keeps the old name, so a second clone would split the repo's worktrees across two.
- **Rewrite a renamed clone's `origin`.** Rejected: it is the operator's clone, and the old name still works.
- **A new notification event for dispatch failures.** Deferred: it adds a settings row, a default sound and a doc entry for a flag that is still experimental. Auto-Workspace Created already reports the dispatch's outcome.
- **Keep `/crow-workspace` a full LLM flow alongside `start-work`.** Rejected: two implementations of one URL path drift. The drift tests from #1803 hold the prompt template, but not the naming, the workspace choice or the retries.

## References

- Epic: [#1802](https://github.com/corveil/crow/issues/1802). Sub-tickets [#1803](https://github.com/corveil/crow/issues/1803) (`start-work`), [#1804](https://github.com/corveil/crow/issues/1804) (the flag and routing), [#1805](https://github.com/corveil/crow/issues/1805) (locking the primary), [#1806](https://github.com/corveil/crow/issues/1806) (this decision's fallback and wrapper).
- Related ADRs: [0004](./0004-manager-auto-permission-mode.md) (amended), [0040](./0040-judgment-in-skills-mechanics-in-crowd.md).
- Code: `Packages/CrowEngine/Sources/CrowEngine/DeterministicDispatcher.swift`, `Packages/CrowEngine/Sources/CrowEngine/DeterministicDispatchFallback.swift`, `Packages/CrowEngine/Sources/CrowEngine/StartWorkRunner.swift`, `Packages/CrowEngine/Sources/CrowEngine/StartWorkRepoClone.swift`, `Packages/CrowDaemon/Sources/CrowDaemon/StartWorkRPCHandlers.swift`, `skills/crow-workspace/SKILL.md`.
