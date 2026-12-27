# 0038 — Decisions made on a decision page are recorded in Corveil

- **Status:** Accepted (amended by [0043](./0043-fewer-skills-one-owner-per-rule.md): the step is a section of the decision-page reference, not a skill)
- **Date:** 2026-12-11
- **Deciders:** @dhilgaertner, @dgershman

## Context

A decision page (`/crow-backlog-brief`, `/crow-triage`, `/crow-release-review`) keeps what a person decided in its own artifact database ([ADR 0037](./0037-decision-pages-publish-items-as-data.md)). The skills' only writes to Corveil were a FollowUp's `ticket_url` and `status`, from `/my-follow-ups` and `/crow-diagnose`. So the org's graph never learned why a ticket was dropped, a flag retired or a change held. And a decision was lost if its page was.

On 9 Dec Andy Toh called the page "the manifestation of the work… the most dense record of the work", which an agent should be able to bring into context. The same call decided to build for Corveil's own SDLC with Corveil's existing tools, not new Corveil features.

## Decision

After a decision-page skill acts on a decided item, one shared step records it as a Corveil `Decision`, through the Corveil MCP server's existing ontology tools (`ontology_create_entity`, `ontology_update_entity`, `ontology_link`). The step is the bundled `crow-record-decisions` skill, and its deterministic half is `record.sh plan`.

- **What is recorded:** the page, the item, the choice, the note, who decided, and what Claude did (`result` or `ticket`). The Decision links to the item's GitHub issue or PR (`REFERENCES`), to the ticket it filed (`PRODUCED`), and from the decider's `Person` (`DECIDED_ON`).
- **When:** only once the item is acted on. That means a final `result` on the brief, a filed ticket or a Later/Drop on triage, and the shipped release (or an agreed hold) on the release review.
- **Idempotent:** `external_id` = `crow:decision:{page id}:{doc id}`. Recording the same item again finds the same entity.
- **Every write goes to the id Corveil returns.** The step calls `ontology_create_entity` with the `external_id` each time, and that call dedups on it. The step then updates and links only the id that call returned. It never writes to an id read from the page (PR #1728 review).
- **On the card:** Claude writes a `corveil` field on the item's decision doc, `{id, of, at, since, pending, acted}` or `{skipped, of, at, acted}`, and each page shows **Recorded in Corveil** or **Not recorded in Corveil**.
  - `of` is the decision's `at` when it was recorded. A changed decision is written again to the same entity.
  - A link whose target the GitHub sensor hasn't read yet is retried for 7 days from `since`, the first record of that version. A retry keeps `since`, so the window doesn't restart. On the brief, retries also end when the card leaves the round's `brief.json`. A shared job keeps only the current round, so an earlier round can't be passed in.
- **A change after the action waits for its own action.** The pages merge a viewer's change over the doc, so Claude's `ticket` and `result` stay on it after the choice changes. They describe the choice Claude acted on.
  - On triage a `ticket` counts only for Kick off, since Later and Drop need no action, as `triage.sh`'s `filed_not_go` already says.
  - Elsewhere, `acted` on the marker holds the `{choice, ticket, result}` recorded. A new choice with the same ticket and result waits, so the Decision never pairs a choice with an action taken for another (PR #1728 review).
- **Never blocking:** without the Corveil MCP server, the step writes a `skipped` marker and records the item on a later run. It runs after the action, so it can't hold one.

## Consequences

- **The graph learns the decisions.** A search for a card's title finds its Decision, with the choice, the note and the outcome, linked to the work it produced.
- **A decision survives its page.** Losing a page no longer loses the decisions made on it.
- **One more Claude-written field on a decision doc.** `corveil` joins `ticket` and `result`. The pages merge viewer writes with `update`, so it survives a viewer's edit. Readers that don't know it ignore it, as the contract says.
- **The release review's decision docs now carry one Claude-written field.** Its rule "never write `decisions`" gains that one exception. The step reads both the current `{value}` + `notes` shape and the contract's `{status, note, by}` shape, so the release review's move onto the contract (#1710) needs no change here.
- **Links can lag.** A ticket filed seconds ago usually isn't in the graph yet, since the GitHub sensor runs behind. The brief's hourly check retries such links. Triage retries them on its next read back.
- **A changed decision replaces its record.** Corveil merges properties, and the step never sends `replace_properties`, so a field left out keeps its old value. The fields that describe the decision are therefore always sent, `""` when empty. The step also removes `PRODUCED` and `DECIDED_ON` edges on the Decision that the current version no longer makes, after reading them with `ontology_related` from the id Corveil returned (PR #1728 review). An empty string means "none" in these fields.
- **The marker is a hint, not a key.** Viewers can write a decision doc, `corveil` included, because the pages declare no row rules. So `record.sh` reads the marker only to decide *whether* to write, never *what* or *where*. A forged marker can make an item record again, onto the same Decision. It can also stop an item from being recorded, and nothing else. The attributions are only as trustworthy as the page itself: `by` names the decider, and `ticket` is the `PRODUCED` target. A viewer who can forge them could already change the decision on the page.
- **`DECIDED_ON` needs one exact name match.** `profiles` gives a teammate's display name and nothing steadier. An email comes only for the viewing user's own entry. So the step links the Person only when exactly one Person in Corveil has that exact name, and otherwise leaves the link out.
- **The record costs MCP calls.** A brief round of 20 cards makes about 20 entity writes, 20 Person searches, up to 60 links, and an edge read for each Decision that already existed, once. Later checks write only what changed. A pending-link retry makes one deduplicated create to find its Decision.

## Alternatives considered

- **The `corveil` CLI.** It has no merge-write verb for entities: `corveil control … ontology-entities-update` replaces the whole property set, which `/my-follow-ups` already forbids.
- **A step written into each skill.** Three copies of the same naming and idempotency rules would drift. One helper, tested once, keeps the key the same everywhere.
- **Mirroring whole pages into Corveil.** Out of scope (phase 3 of #1707). One Decision per item is the dense record that was asked for.
- **Dedup by name only.** A ticket can come back months later with the same title and choice. Two different decisions must not merge, so the name carries the run and the item, and `external_id` carries the page and the doc id.
- **A local ledger of what was recorded.** It would live on one machine. A shared job's next run may be on the other one, and the operator can't see the ledger. The marker on the decision doc is visible on the card, to both operators.

## References

- Ticket: [#1713](https://github.com/corveil/crow/issues/1713), part of epic [#1707](https://github.com/corveil/crow/issues/1707)
- Contract: [`docs/decision-pages.md`](../decision-pages.md#recording-decisions-in-corveil)
- Related ADRs: [0020](./0020-first-class-corveil-integration.md), [0037](./0037-decision-pages-publish-items-as-data.md)
- Code: `skills/crow-decision-pages/` (`REFERENCE.md`, `record.sh`; the `crow-record-decisions` skill until [ADR 0043](./0043-fewer-skills-one-owner-per-rule.md)), and the Phase 7/8 steps of `skills/crow-backlog-brief/SKILL.md`, `skills/crow-triage/SKILL.md` and `skills/crow-release-review/SKILL.md`
