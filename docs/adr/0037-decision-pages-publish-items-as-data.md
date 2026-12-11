# 0037 — Decision pages publish their items as data next to the page

- **Status:** Accepted
- **Date:** 2026-12-11
- **Deciders:** @dhilgaertner, @dgershman

## Context

Three bundled skills publish a **decision page**: a private claude.ai Artifact where the operator decides a set of items and Claude reads the decisions back and acts. They are `/crow-triage`, `/crow-backlog-brief` and `/crow-release-review`. Each defined its own page, and the brief copied triage's.

- **Brief and triage already agree on decisions.** One doc per item in collection `decisions`, shaped `{status, note, by, at, ticket}`, plus `result` on the brief. Only Claude writes `ticket` and `result`.
- **The release review doesn't.** It splits a decision across `decisions {value}` and `notes {text}`, and adds `checks` and `runbook`.
- **Items exist only inside the page.** Triage's SKILL says "Item content lives in the page source; decisions live only in the db", and the brief says the same of its cards. The local `items.json` or `brief.json` is an input to the page build, and each skill shapes it differently.

So nothing outside a page can tell what it asks, or what is still waiting, without parsing its HTML. That blocks the control room (#1707 T6), Crow's MCP server (T10), Corveil records (T7) and any other renderer.

Two remarks from the founders shaped the answer. On 8 Dec: "our dashboards need to become more like artifacts and have their data stored somewhere." On 9 Dec, on not over-building: build the capabilities you need without tying the SDLC to Claude artifacts, and let anything bigger "rise to its own level based out of necessity."

## Decision

Every decision page keeps one contract, specified in [`docs/decision-pages.md`](../decision-pages.md):

- **Items as data.** Each build writes the page's items to `published/items.json` in the page's folder, as an envelope `{contract, surface, title, run_id, run_at, page_url, items}`. Each item is `{id, title, summary, recommend, risk, choices, evidence, url, group}`. Each publish sends that file through the Artifact tool's `files`, served at `items.json` next to the page.
- **Decisions.** Collection `decisions`, doc id = item id, `{status, note, by, at}`, written by viewers. `status` is one of the item's `choices` values, or `null`.
- **Actions.** `ticket` and `result` on the same doc, written only by Claude. A `result` that starts with `Pending:` is interim.

`/crow-triage` and `/crow-backlog-brief` adopt it now, with no change to their decision docs, so pages already out keep working. The release review and `/flag-audit` move onto it in their own tickets.

## Consequences

- **Readers don't parse HTML.** The served `items.json` and the `decisions` collection answer "what does this page ask, and what is waiting" for any reader with access to the page.
- **The data doesn't depend on claude.ai.** The local copy under `published/` sits next to `artifact-url` on the operator's machine, so Crow can read it without claude.ai. That is the "not tied to Claude artifacts" half of the 9 Dec remark. Nothing new is stored anywhere else: Corveil records (T7) and a listing (T6) come when they're needed.
- **Item content now has two copies:** the page's embedded data and `items.json`. Both come from one build and go out in one publish. A republish that leaves out `files` keeps the old `items.json`, so both skills pass it on every publish.
- **`page_url` is `null` in the first version's served copy.** The URL exists only once the first publish returns it. The skill builds again to fill in the local copy and doesn't publish a second time: the served copy gets it on the next publish, and whoever reads the served file already knows the URL.
- **A versioned contract to keep.** `contract` is `decision-page/1`. Readers ignore fields they don't know. A new field is documented first, and changing or removing one changes the version.
- **`choices` and `recommend.choice` make the brief's buttons and recommendations machine-readable.** Triage recommendations are free text ("Pick 8 or 8-alt"), so theirs map to no choice (`null`).

### Amendment — #1712: a registry lists the pages

T6 needs one place that says which pages exist, when each last ran, and how many items wait on a person. The listing this ADR deferred is a small registry, built only as far as that needs:

- **Where.** `{devRoot}/.claude/pages.json`, one record per page keyed by URL: `{url, surface, items, decisions, session, title, registered_at, last_run}`. Only `crowd` writes it (`crow page register`, `crow page remove`), under one process-wide lock, rewriting the small file atomically. It isn't in `store.json`: a page isn't a session, nothing reaps it, and a person can read the file.
- **Paths, not data.** A record holds the path of the page's local `published/items.json` and of its last decisions read, never their contents. `crow page list` reads both on every call and counts the items **waiting on a person** (this contract's rule). So the count moves as soon as a skill's read-back lands, with no second register, and there is no copy to go stale. The cost is a little file reading per list, for a handful of pages.
- **Register on every publish.** The skills call `crow page register` after each publish. The URL is the key, so a republish updates in place and moves `last_run`. Flags left out keep what was stored.
- **Local-only writes.** `page-register` records host paths that `crowd` then reads, so a remote `/rpc` peer is refused, as with `skin-add`.
- **One machine.** Each machine keeps its own registry. Sharing it between machines is out of scope, so the control room page (`/crow-control-room`) runs as a local job.
- **Readers.** `crow page list`, `/crow-control-room`, and the session's Artifacts strip (T9, #1715: `list-artifacts`'s `pages`, read through the same code as `page-list`), so they agree on the count. MCP (T10, #1716) reads `page-list` as `list_pages`, and one page's items through `page-get` (`crow page get`) as `get_page`, which computes the items and the count from one read so they agree too. Both are reads under `sessions:read`, and drop the registered paths.

## Alternatives considered

- **The page loads `items.json` instead of embedding its data.** That gives one copy, but it changes every page and makes a page blank when the fetch fails. Page changes are out of scope here; this can come later without changing the file.
- **Items in the artifact's db (an `items` collection).** That seeds the db at publish, which both skills forbid. Any Contributor could edit the items, and reading them would need `ArtifactData` and a claude.ai login.
- **Readers parse each page's HTML.** Brittle: every page's markup differs, and a page restyle would break every reader.
- **Store items in Corveil or `crowd` now.** That ties the loop to a store before anything needs it, which the 9 Dec remark warns against. T7 records decisions in Corveil when it's needed.
- **Write the file as `items.json` beside `page.html`.** Triage's input is already `{slug}/items.json`, and renaming it would break every existing triage folder. A `published/` folder also lets the Artifact tool's `root` serve the file at `items.json`.

## References

- Ticket: [#1708](https://github.com/corveil/crow/issues/1708), part of epic [#1707](https://github.com/corveil/crow/issues/1707)
- Contract: [`docs/decision-pages.md`](../decision-pages.md)
- Code: `skills/crow-triage/triage.sh` (`build`), `skills/crow-backlog-brief/brief.sh` (`build`), and their `SKILL.md`
