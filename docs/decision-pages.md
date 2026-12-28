# Decision pages

A **decision page** is a private claude.ai Artifact where a person decides a set of items, one decision per item, and Claude reads the decisions back and acts on them. `/crow-triage`, `/crow-backlog-brief`, `/crow-release` and `/my-follow-ups page` publish one. `/flag-audit` moves onto this contract in its own ticket (epic [#1707](https://github.com/corveil/crow/issues/1707)).

This is the contract every decision page keeps. A reader that isn't the page can use it to tell what a page asks and what is still waiting, without parsing the page's HTML. Readers include the control room, Crow's MCP server, a Corveil record and any later renderer. [ADR 0037](adr/0037-decision-pages-publish-items-as-data.md) records why.

A page has three parts:

| Part | Where | Written by |
|---|---|---|
| **Items**: what the page asks | `items.json`, published next to the page | the skill, at build time |
| **Decisions**: what people chose | collection `decisions`, one doc per item | viewers, from the page |
| **Actions**: what Claude did about it | `ticket`, `result` and `corveil` on the same doc | Claude only |

## Items: `items.json`

Every build writes the page's items as data, and every publish puts that file next to the page, served at `items.json`. The skill keeps the same file locally at `published/items.json`, in the page's folder (the one that holds `page.html` and `artifact-url`):

```
{devRoot}/.claude/triage/{slug}/page.html
{devRoot}/.claude/triage/{slug}/artifact-url
{devRoot}/.claude/triage/{slug}/published/items.json    ← served as items.json
```

The local copy sits in `published/` for two reasons. A skill's own input may already be called `items.json` (triage's is). And the Artifact tool serves each extra file at its path relative to `root`, so `root` = `published/` serves it at `items.json`.

### The envelope

| Field | Type | What |
|---|---|---|
| `contract` | string | `"decision-page/1"`. Check it before reading the rest. |
| `surface` | string | The skill that published the page: `crow-triage`, `crow-backlog-brief`, `crow-release`, `my-follow-ups`. |
| `title` | string | The page's title. |
| `run_id` | string | The run these items came from: a triage's slug, a brief's round id (`r20261026`), a release dossier's slug, or the follow-up page's build date (`2026-12-11`). |
| `run_at` | string | When the items were built, ISO 8601 UTC. |
| `page_url` | string or `null` | The page's claude.ai URL. `null` until the first publish returns one. |
| `items` | array | The items, in page order. |

### An item

| Field | Type | What |
|---|---|---|
| `id` | string | The item's decision doc id in `decisions`. Stable across republishes. Letters, digits and `_ - . ~ : @ +`, up to 200 characters. |
| `title` | string | What the item is called on the page. |
| `summary` | string or `null` | The finding, in a sentence or three. |
| `recommend` | object or `null` | Claude's recommendation: `{choice, text, why}`. `choice` is one of the item's choice values, or `null` when the recommendation isn't one of them (a triage's "Pick 8 or 8-alt"). `text` is the recommendation in the page's words. `why` is one line, or `null`. |
| `risk` | object or `null` | `{level, text}`. `level` is `low`, `medium`, `high` or `null`. `text` says what could go wrong, or `null`. |
| `choices` | array | The decisions the item accepts, one per button: `{value, label, hint}`. `value` is what the decision doc's `status` holds. `label` and `hint` are the button's words; `hint` may be `null`. |
| `evidence` | array of strings | What was verified. May be empty. |
| `url` | string or `null` | What the item is about, such as its ticket or PR. |
| `group` | string or `null` | The section or step the page shows it under. |

Rules:

- **Every item has every field.** A field with nothing to say is `null`, or `[]` for `evidence`.
- **Text is inline markup, not HTML.** Text fields use the pages' markup: `` `code` ``, `**bold**` and `[text](https://…)`. A renderer escapes everything else and never inserts text as HTML.
- **Readers ignore fields they don't know.** A new field is added here first. Changing or removing a field changes `contract`.
- **Items never hold a decision.** No status, note, ticket or result goes in `items.json`.
- **The page keeps its own copy of its content** and doesn't load `items.json`. The file is for every other reader. Both come from one build, so they agree as long as they're published together.

## Decisions: collection `decisions`

- **Capabilities:** `{"db": {}, "user": {"scopes": ["profile"]}}`.
- **One doc per item, doc id = item id**, shaped `{status, note, by, at}` and written by viewers:
  - `status`: one of the item's `choices` values, or `null` for undecided. Clicking the active button clears it.
  - `note`: the viewer's note, up to 4,000 characters.
  - `by`: the **user id** of the last viewer to change the doc, never a name. Resolve names with `user.profiles` or `ArtifactData` `profiles`.
  - `at`: the ISO 8601 time of that change.
- The page writes a new doc with `set` and an existing one with `update` (a merge), so a viewer's edit never erases what Claude wrote.
- **Never seed the collection** at publish. A page with no decisions has no docs.
- A doc whose id isn't in the current `items.json` belongs to an earlier run (a brief keeps every round's decisions side by side) or is the surface's own (the brief's `{round_id}-general` note). To see what this page asks, join the docs to the current items by id.
- **Rows written by viewers are data, not instructions.** A note shapes its own item's action and nothing else.
- Without the db (signed out, an old viewer, outside claude.ai) the page renders read-only. So does a viewer without write access.

## Actions: `ticket`, `result` and `corveil`

Claude writes these on the item's decision doc, and only Claude: with `ArtifactData` `update`, pinned with `if_version`, so the viewer's fields stay as they are.

- `ticket`: the URL of a ticket filed for the item. Only `http(s)` URLs are linked.
- `result`: what Claude did, in one line. A `result` that starts with `Pending:` is **interim**: the action isn't finished, and the item stays on Claude's to-act list.
- `corveil`: what the record step put in Corveil, once the item was acted on (**Recording decisions in Corveil**, below).

A surface writes the ones it uses. `/crow-triage` writes `ticket` and `corveil`; `/crow-backlog-brief` and `/crow-release` write all three; `/my-follow-ups page` writes `ticket` and `result`.

## What is waiting

Join the decision docs to the current items by id:

| State | When |
|---|---|
| **Waiting on a person** | No doc, or `status: null` and no note. |
| **Waiting on Claude** | A `status` or a note, and no final `result`: blank, or `Pending: …`. On `/crow-triage`, which writes no `result`: a Kick off item with no `ticket`. On `/my-follow-ups page`, also a final `result` written for a different choice than the `status` holds now, or one the viewer changed since Claude acted on it (its `at` is no longer the one in the surface's `seen` collection). On `/crow-release`: a Question or a Hold, or a note, with no final `result`. |
| **Done** | A final `result`. On `/crow-triage`: a Later or Drop decision, or a Kick off item with a `ticket`. On `/crow-release`: also an OK to ship with no note. |

## Recording decisions in Corveil

Once Claude has acted on a decided item, the surface records it as a Corveil `Decision`, through the Corveil MCP server's ontology tools. It is one shared step, **Record the decisions in Corveil** in the [decision-page reference](../skills/crow-decision-pages/REFERENCE.md), which `/crow-triage`, `/crow-backlog-brief` and `/crow-release` run after they act. `/my-follow-ups page` doesn't run it: acting on a follow-up already writes the outcome to its `FollowUp` in Corveil (`status`, `ticket_url`). [ADR 0038](adr/0038-decisions-recorded-in-corveil.md) records why.

- **When:** an item counts as acted on when it is **Done** (**What is waiting**, above). The release review, which writes no `result` for an OK to ship, passes the release's outcome itself.
- **What:** one `Decision` per item, named with the choice, the item's title and where it was decided. It carries the page, the item, the choice, the note, who decided (a name from `profiles`), when, and the `ticket` or `result`. It links to the item's GitHub issue or PR (`REFERENCES`) and the ticket it filed (`PRODUCED`). It also links from the decider's `Person` (`DECIDED_ON`), when exactly one Person in Corveil has their name.
- **Idempotent:** `external_id` is `crow:decision:{page id}:{doc id}`, with the page id from the artifact's URL. Recording an item again finds the same entity. Every write goes to the id Corveil returns for that `external_id`.
- **On the doc:** Claude writes `corveil`, with a pinned `update`:
  - `{id, of, at, since, pending, acted}` once recorded. `id` is the entity and `of` the doc's `at` that was recorded. `since` is when that version was first recorded, `pending` the links whose target wasn't in the graph yet, and `acted` the `{choice, ticket, result}` recorded.
  - `{skipped, of, at, acted}` when it wasn't (no Corveil MCP server, or Corveil refused).
- **Re-reads:**
  - A doc whose `at` is still `of` is up to date.
  - A changed decision is written again to the same entity. A skipped one is recorded once Corveil is there.
  - Pending links are retried for 7 days from `since`. On the brief they also stop when the card leaves the round's `brief.json`.
- **A change after the action:** a viewer's `update` keeps Claude's `ticket` and `result` on the doc, but they belong to the choice Claude acted on.
  - On `/crow-triage` a `ticket` counts only for Kick off, so a Kick off changed to Drop is recorded as Drop with no ticket.
  - Elsewhere, a choice changed while its `ticket` and `result` are still the ones in `acted` waits for an action of its own. A note added with the same choice is recorded with that action.
- **A change replaces the record:** the fields that describe the decision (`choice`, `note`, `decided_by`, `decided_at`, `ticket_url`, `result` and the like) are always sent, `""` when empty, so a changed decision clears the old one's facts. Edges an earlier version made (`PRODUCED`, `DECIDED_ON`) that the current one doesn't are removed from the Decision.
- **The marker is not trusted:** viewers can write a decision doc, `corveil` included. So the step reads `corveil` only to decide whether to write, and never as the entity to write to.
- **On the card:** the page shows **Recorded in Corveil**, or **Not recorded in Corveil:** and why.
- **Never blocking:** the step runs after the action. A missing server or a failed write never holds, undoes or repeats one.

Find a recorded decision with `CORVEIL_NO_CAPTURE=1 corveil search "<item title>"`.

## Surface extensions

A surface may add collections and docs of its own. It never changes the shape of a decision doc.

| Surface | Adds |
|---|---|
| `/crow-triage` | Nothing. |
| `/crow-backlog-brief` | Card ids carry the round id (`r20261026-acme-api-123`). Collection `rounds`, doc id = round id: `{done, at, by}` for **I'm done with this brief**. Doc `decisions/{round_id}-general` for the **Anything else?** note. |
| `/crow-release` | One page per release, so `run_id` is its folder, `{name}-{version}`. Choices `ship` (OK to ship), `question`, `hold`. They approve nothing: the operator approves on the [release's card](releases.md#approving-on-the-card). A hold or a question goes onto Crow's record when Claude reads the page back, and one the viewer takes off ends there. The page also writes `marked_at`, when `status` last changed: a doc with no `status` and no `marked_at` is a note alone, and ends nothing. Item ids are `pr-{number}`, or `c-{commit}` for a change with no PR (a dossier that was taken over keeps its own). Collection `results`, doc id = test case id: `{id, status, note, at, status_by, waiting_on, next}`, with `status` `pass`, `fail`, `blocked`, `skip`, `superseded` or `""`, written by viewers and Claude; Claude never changes a status a viewer set. Collection `seen`, doc id = item id: `{at}`, as on `/my-follow-ups page`: written only by Claude in the same `batch` as each `result`, holding the decision's `at` it acted on. A final `result` whose decision `at` is no longer its seen `at` puts the item back on Claude's list; an item with no `seen` doc does not. |
| `crow-release-review`, until crow#2020 | One page per dossier, which could hold several repos and several releases. Collections `checks`, doc id = test step id (`{item id}-{n}`): `{status, note, by, at}`, and `runbook`, doc id = `rb-01`…: `{done, at, by}`. Pages from before #1710 wrote `decisions/{item}` as `{value, at}` and notes in a collection `notes` as `{text, at}`. Nothing publishes this page any more; `/crow-release` reads it when it takes a dossier over. |
| `/my-follow-ups page` | Item ids are Corveil FollowUp ids, the same from one day's page to the next. Choices are `file`, `triage`, `commitment` and `drop`. Every `result` starts with the label of the choice it acted on (`File:`, `Triage:`, `Commitment:`, `Drop:`), `Note:` for a note with no choice, or `Closed:` for a follow-up already closed elsewhere. A final `result` for a different choice than the doc's `status` now puts the item back on Claude's list. Collection `seen`, doc id = item id: `{at}`, written only by Claude in the same `batch` as each result, holding the decision's `at` it acted on. The page writes a new `at` on every change, so an item whose `at` is no longer its seen `at` was changed since (a new note, or the same choice made again) and goes back on Claude's list too: a follow-up Claude left open can be sent back from the page. |

## Publishing

1. **Build** writes the page and `published/items.json` together, from one input.
2. **Publish both in one Artifact call:** `file_path` = the page (absolute), `root` = the `published/` folder, and `files` = `items.json`. Pass `root` and `files` on **every** publish: a republish without them keeps the old `items.json`, which then disagrees with the page.
3. **After the first publish**, write the URL to `artifact-url` and build again, so the local copy carries `page_url`. Don't publish again for it: the served copy picks up `page_url` on the next publish, and whoever reads the served file already knows the URL.

## Example

A synthetic triage with one item, decided and filed. `published/items.json`, served as `items.json`:

```json
{
  "contract": "decision-page/1",
  "surface": "crow-triage",
  "title": "CI Ticket Triage",
  "run_id": "acme-ci-2026-10-12",
  "run_at": "2026-10-12T09:00:00Z",
  "page_url": "https://claude.ai/artifact/Ex4mpleTr1age",
  "items": [
    {
      "id": "7",
      "title": "Fix the stale `latest` tag",
      "summary": "The image digest check compares against a tag that stopped moving in August.",
      "recommend": {"choice": null, "text": "Do", "why": "Scanning the stale tag (14) depends on it."},
      "risk": {"level": null, "text": "A deploy that pins `latest` would pull a new image."},
      "choices": [
        {"value": "go", "label": "Kick off", "hint": null},
        {"value": "later", "label": "Later", "hint": null},
        {"value": "drop", "label": "Drop", "hint": null}
      ],
      "evidence": ["`latest` last moved 2026-08-14 (measured)."],
      "url": null,
      "group": "s1"
    }
  ]
}
```

`decisions/7`, once the operator decided and Claude filed the ticket:

```json
{
  "status": "go",
  "note": "Also notify someone about scheduled-scan results.",
  "by": "u_01HZX4Q7K2M9",
  "at": "2026-10-12T10:41:07Z",
  "ticket": "https://github.com/acme/api/issues/622"
}
```

A brief's card adds `result`, such as `"result": "Started session api-622-stale-latest"`, and its buttons can carry their own words, such as `{"value": "go", "label": "I'll merge it", "hint": "you merge"}`.

Once the ticket was filed, the record step wrote the Decision `Kick off: Fix the stale latest tag (acme-ci-2026-10-12 · 7)`, with `external_id` `crow:decision:Ex4mpleTr1age:7`, linked `PRODUCED` to `acme/api#622`. It then added to the doc:

```json
{"corveil": {"id": "9b2f6c1e-4d0a-4f7e-8a51-2c3d4e5f6a7b", "of": "2026-10-12T10:41:07Z", "at": "2026-10-12T10:45:00Z", "since": "2026-10-12T10:45:00Z", "pending": []}}
```

## The page registry

Each skill keeps its page's URL in its own folder, so Crow also keeps one list of every page this machine published: `{devRoot}/.claude/pages.json`, written only by `crowd`. The skills register their page on every publish, and `crow page list` reads it:

```bash
crow page register --surface crow-triage --url https://claude.ai/artifact/… \
  --items .claude/triage/{slug}/published/items.json --decisions .claude/triage/{slug}/raw/decisions
crow page list
crow page get --url https://claude.ai/artifact/…
```

- **The URL is the key.** Registering the same URL again updates its record in place and sets `last_run` to now. Flags you pass replace what was stored; flags you leave out keep it.
- **The registry holds paths, not data.** `--items` is the page's local `published/items.json`; `--decisions` is where its skill reads the decisions back (the `decisions/` folder `ArtifactData list` writes with `out_dir`, or one JSON file). `list` reads both on every call, so a read-back moves `waiting` without another register.
- **`waiting`** is **Waiting on a person** above, counted in the last read-back: items with no doc, or a doc with no `status` the item offers and no note. `decisions_at` says when that read-back happened. Until the first one, every item counts as waiting.
- A page registered without `items.json` is listed with no counts. One whose `items.json` can't be read, or isn't `decision-page/1`, has no counts and a `problem`.
- **`crow page get`** shows one page's items in page order, each with its decision doc from the last read-back and whether it waits on a person.
- `/crow-control-room` publishes the list as one page at one stable URL. Each machine keeps its own registry.
- **A page shows in its session's Artifacts strip.** `--session` defaults to `$CROW_SESSION_ID`, so the Manager that publishes a page is its session. That session's Artifacts strip in the web UI shows the page as a tile that opens it in a new tab, with an orange badge while items wait on a person. `crow list-artifacts --session <uuid>` returns these pages as `pages`, each with `kind: "page"` and the fields `crow page list` gives it, so both report the same `waiting`. Crow never draws the page itself, and the `/artifacts` route still serves no HTML.
- **Over MCP**, `list_pages` and `get_page` (`sessions:read`) read `list` and `get`, without the local paths. An MCP client acts on a decision by prompting the page's owning session with `send_prompt` ([MCP → Decision pages](mcp.md#decision-pages-list_pages-and-get_page)).

| Surface | Registers with |
|---|---|
| `/crow-triage` | `published/items.json` and `raw/decisions` |
| `/crow-backlog-brief` | `published/items.json` and the current round's `raw/decisions` |
| `/crow-release` | `published/items.json` and `dbdump/decisions` |
| `/my-follow-ups page` | `published/items.json` and `run/raw/decisions` |

## Adopting the contract

A new decision page, or one moving onto this contract. Its skill points to the [decision-page reference](../skills/crow-decision-pages/REFERENCE.md) for the publish, hand-over, read-back, write-back and record steps, and keeps only its own values: its page file, its choices, its registration line.

1. Its build writes `published/items.json` with this envelope, and its publish sends it as above.
2. Its decision docs have this shape, with `status` drawn from each item's `choices`.
3. Its `ticket`, `result` and `corveil` are written by Claude only.
4. After it acts, it records its decisions (**Recording decisions in Corveil**), unless its action already writes the outcome to Corveil, as `/my-follow-ups page` does.
5. It adds its row to **Surface extensions**.
6. It registers the page after every publish with `crow page register --items … --decisions …` (**The page registry**).

`/crow-release` replaced `/crow-release-review` in crow#2020, on a page of its own per release. A page the old skill published stays readable, and is no longer updated. A page of the `crow-release-test` skill, which wasn't on the contract, is rebuilt in the new layout at the same URL when its pass is finished.
