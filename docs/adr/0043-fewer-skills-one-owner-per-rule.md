# 0043 — Fewer skills: one owner per rule, and a shared reference for decision pages

- **Status:** Accepted; amended 2026-12-27 (crow#2020, one release skill)
- **Date:** 2026-12-26
- **Deciders:** @dhilgaertner

## Context

Crow bundled 17 skills beside `crow-cli`, added one at a time. Three pairs answered the same request: `/crow-workspace` and `/crow-batch-workspace` both start work, `/crow-diagnose` and `/crow-create-ticket` both file a ticket, `/crow-catch-up` and `/crow-modernize` both ask whether old work still matters. An operator, or an agent, had to know which of the two to pick.

Copies of a rule had drifted apart. One skill started sessions in parallel and another said never to. Three gave different answers on which labels a new ticket gets and who it is assigned to, and several restated who may add `crow:merge`. The steps for a decision page (publish, hand over, read back, write back, record in Corveil) were written out in each page skill. One skill told the agent to read `config.json` whole, a file that can hold a gateway key.

## Decision

**A skill exists for a question the operator asks, and each rule is written in one place that the others point to.**

- **Three skills fold into the one that answers the same question.** `crow-batch-workspace` into `crow-workspace` (one URL, several, or a description). `crow-create-ticket` into `crow-diagnose` as its quick mode. `crow-modernize` into `crow-catch-up` as its PR mode, which auto-rebase now hands old PRs to.
- **`crow-record-decisions` is no longer a skill.** Nobody asks for it by name. It becomes a section of `skills/crow-decision-pages/REFERENCE.md`, a folder with no `SKILL.md` that ships beside the skills. Every page skill points there and keeps only its own values.
- **One owner per rule.**

  | Rule | Owner |
  |---|---|
  | A new ticket's labels and assignee | `crow-diagnose`, **Labels and assignee** |
  | Starting several sessions: one at a time | `crow-workspace`, **Several sessions** |
  | Who adds `crow:merge` | `crow-workspace`, **Who adds `crow:merge`** |
  | Decision-page steps | `crow-decision-pages/REFERENCE.md` |

- **No skill reads `config.json`.** A workspace's settings come from `crow workspace list`, `get` and `repos` and `crow defaults get`, which blank secrets.
- **Old names still lead somewhere.** `commands/<old name>.md` is a stub that says where the skill went and runs it. Its `disable-model-invocation: true` keeps it out of the model's list, so it costs no context and can't compete for a request. A stub runs when the old name is what the prompt starts with: typed, or sent by Crow as a job's or a new session's first prompt. It doesn't run where Claude Code refuses such commands (its own session-scoped scheduled tasks), or where the name comes later in a prompt, as when a Manager's prompt follows its workspace brief. Under Crow, the Manager context's "Old names moved" line covers those. A scheduled task outside Crow has to be edited.
- **The scaffolder removes what it no longer installs.** `Scaffolder.retiredSkills` names each retired skill and the files Crow wrote for it. Only those files are deleted. A file the operator added keeps its folder, and a symlink is never followed.

`scripts/check-workspace-custom-instructions.sh` holds the owners, the pointers and the stubs in place.

This amends [ADR 0038](./0038-decisions-recorded-in-corveil.md): the record step is a section of the reference and not a skill. What it records doesn't change, including the `external_id` and the `recorded_by: "crow-record-decisions"` property, so decisions already in Corveil still match.

**One release skill (amended 2026-12-27, [#2020](https://github.com/corveil/crow/issues/2020)).** `crow-release-review` and `crow-release-test` fold into `crow-release`. "What is in this release, and may it ship?" and "does it work?" are one question about one release, and the operator had to carry the answer from one skill, page and folder to the other. What both worked out for themselves (the changes, the outcome, what is approved) now comes from Crow's record ([ADR 0046](./0046-one-record-per-release-and-a-recipe-per-repo.md)). Their old arguments still mean something: the skill's `references/takeover.md` maps them, because a scheduled job may send them. A retired skill can have subfolders, so the scaffolder removes those too, once they are empty.

## Consequences

- 13 skills instead of 17, 12 since #2020, and 11 since the merge train retired `crow-ci-queue` ([#1983](https://github.com/corveil/crow/issues/1983)). A Manager could be in the middle of that one, so the scaffolder leaves a script in place of its `queue.sh` that says to stop.
- Several sessions start more slowly: in order, where the batch skill ran its setups at once.
- A plain ticket no longer gets `crow:auto` unless the operator asks for Crow to start it, so filing one doesn't start a session by itself.
- A page skill needs a second read, of the reference, when it publishes. In return a fix to the steps is made once.
- The next retired skill needs three things: an entry in `retiredSkills`, a stub, and its name in the check script.

## Alternatives considered

- **Six skills**, one per SDLC stage. Out of scope for #1985: it needs its own evaluation.
- **Delete the old names outright.** A name typed from habit, or one that starts a saved Crow job's prompt, would then fail with no hint.
- **Keep the old skills as short `SKILL.md` pointers.** Their descriptions would stay in every session's skill list and still compete with the real ones.

## References

- Ticket: [#1985](https://github.com/corveil/crow/issues/1985)
- Related ADRs: [0032](./0032-slim-manager-context-on-demand-cli-reference.md), [0037](./0037-decision-pages-publish-items-as-data.md), [0038](./0038-decisions-recorded-in-corveil.md), [0040](./0040-judgment-in-skills-mechanics-in-crowd.md), [0041](./0041-deterministic-dispatch-primary-manager-not-a-target.md)
- Code: `skills/`, `commands/`, `Packages/CrowEngine/Sources/CrowEngine/Scaffolder.swift`
