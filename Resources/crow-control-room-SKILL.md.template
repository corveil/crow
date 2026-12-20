---
name: crow-control-room
description: >-
  Publish the control room: one private claude.ai Artifact at one stable URL
  that lists every decision page registered with Crow, each with its last run
  and how many items wait on a person, plus the trial flags waiting on a
  verdict. Use when the user asks for the control room, which decision pages
  exist, or what is waiting on them.
---

# Crow Control Room Skill

> **Needs Crow.** This skill drives the `crow` CLI and the Crow daemon behind it. If `crow` isn't installed, or a `crow` command fails because it can't reach the daemon (`connection failed`), say in one sentence that Crow isn't running here, and stop.

## Purpose

The decision pages are where the operator works: the daily brief, triage pages, the release dossier. Each skill keeps its own page's URL in its own folder, so without this page the operator has to remember every link. The control room is the one page they keep open:

1. Every decision-page skill **registers** its page with Crow on every publish (`crow page register`).
2. `crow page list` reads the registry and, for each page, its local `items.json` and its last decisions read, and says how many items **wait on a person**.
3. This skill turns that list into one page, publishes it at **one stable URL**, and republishes the same URL on every run.

It also lists the **trial flags** that wait on a person (#1810): each new Crow feature runs as a one-week trial flag (`crow flag list`), and a trial past its expiry with no verdict, or within 2 days of it, needs someone to keep or kill it.

**In scope:** building and publishing the control room, keeping it current on a schedule, and handing new trial-flag verdicts to `/crow-record-decisions` (**Phase 4**). **Out of scope:** deciding anything. The control room holds no decisions and writes none. Each page's own skill reads its decisions back on its own run.

## Requirements

- A Manager running **Claude Code signed in to claude.ai**, with the **`Artifact`** tool, to publish.
- `crowd` running, for `crow page list` and `crow flag list`, and `jq` 1.6 or newer, for `control-room.sh`. An older `crowd` with no `crow flag` still builds the page, with no trial flags.

**Without the Artifact tool** (Cursor, Codex, OpenCode Managers, or Claude Code without a claude.ai login), show the list in chat instead (**Phase 3**), skip the publish, and still record trial-flag verdicts (**Phase 4**).

## Activation

This skill activates when:
- The user invokes `/crow-control-room`
- The user asks for the control room, or for "every decision page" and what is waiting on them
- A scheduled job's prompt is `/crow-control-room` (**Scheduling**)

## Files

| Path | What |
|---|---|
| `${CLAUDE_SKILL_DIR}/control-room.sh` | The deterministic helper: `build` reads `crow page list` and writes the page. |
| `${CLAUDE_SKILL_DIR}/page.html` | The page template. Never edit it or a built page by hand: build again. |
| `{devRoot}/.claude/pages.json` | The registry. Written only by `crowd` (`crow page register`, `crow page remove`); never edit it by hand. |
| `{devRoot}/.claude/control-room/page.html` | The built page. You publish this exact file path. |
| `{devRoot}/.claude/control-room/pages.json` | The `crow page list` output the last build read. |
| `{devRoot}/.claude/control-room/flags.json` | The `crow flag list` output the last build read. Removed when the read fails, so nothing acts on a stale list. |
| `{devRoot}/.claude/crow-flags/recorded.json` | Which trial-flag verdicts are in Corveil. Written only by `/crow-record-decisions` (`record.sh flags-mark`); the build only reads it. |
| `{devRoot}/.claude/control-room/artifact-url` | The published URL, one line. Every later run republishes it. |

`control-room.sh` runs `crow page list` and `crow flag list`, which talk to `crowd`'s socket, so run it with `dangerouslyDisableSandbox: true`. It only writes under `.claude/control-room/`. In a Crow dev root it is pre-approved (`Bash(bash ${CLAUDE_SKILL_DIR}/control-room.sh *)`).

## What the registry holds

One record per page, keyed by URL. The skills that publish a decision page register it on every publish:

| Skill | Registers |
|---|---|
| `/crow-triage` | `--surface crow-triage`, its `published/items.json`, and `raw/decisions` |
| `/crow-backlog-brief` | `--surface crow-backlog-brief`, its `published/items.json`, and the current round's `raw/decisions` |
| `/crow-release-review` | `--surface crow-release-review`, its dossier's `published/items.json`, and `raw/decisions` |

A page published some other way can be registered by hand:

```bash
crow page register --surface my-skill --url https://claude.ai/artifact/… --items .claude/my-skill/published/items.json --decisions .claude/my-skill/raw/decisions
```

`crow page list` prints each page's `surface`, `url`, `title`, `last_run` (its last publish), `session` and `session_name`, `run_id` and `run_at` from its `items.json`, `item_count`, and `waiting`: the items with no decision doc, or a doc with no `status` and no note, in the last decisions read (`decisions_at`). Until the page's skill has read its decisions back once, every item counts as waiting. A page whose `items.json` can't be read says why in `problem`.

## The trial flags

`crow flag list` prints every registered trial flag with its `state`: `off`, `on`, `needs_verdict` (past `expires_at` with no verdict; it stays on), `kept` or `killed`. The build shows a flag, and counts it as waiting on a person, when it is `needs_verdict`, or `on` with `expires_at` within 2 days (`expiring_soon`). It shows each one's key (linked to the issue that added it), summary, owner, metric, start, expiry and verdict, never its per-session overrides.

A verdict is given with:

```bash
crow flag verdict <key> keep --note "why"
crow flag verdict <key> kill --note "why"
```

`kill` also turns the flag off. Each verdict with no mark in `.claude/crow-flags/recorded.json` counts in `flags_to_record`: a `kept` or `killed` flag's, and each one in a flag's `earlier_verdicts` (a trial that a new `crow flag on` or `crow flag off` replaced before it was recorded). So does a verdict recorded with a link still `pending` (its issue or Person wasn't in the graph yet) while `/crow-record-decisions` retries it: 7 days from the mark's `since`.

## Phase 1: Build

Run from `{devRoot}`, with `dangerouslyDisableSandbox: true`:

```bash
bash ${CLAUDE_SKILL_DIR}/control-room.sh build
```

It runs `crow page list`, saves the output as `.claude/control-room/pages.json`, runs `crow flag list` and saves it as `.claude/control-room/flags.json`, and writes `.claude/control-room/page.html`. It prints one JSON object:

| Key | What |
|---|---|
| `status` | `ok` |
| `out` | The built page's absolute path. Publish this. |
| `page_url` | The URL in `artifact-url`, or `null` before the first publish. |
| `pages` | How many pages it lists. |
| `waiting` | Items waiting on a person: across every page, plus `flags_waiting`. |
| `pages_waiting` | Pages with at least one item waiting. |
| `not_counted` | Pages with no count: no `items.json`, or one that can't be read. |
| `problems` | `{url, surface, title, problem}` for each page whose `items.json` can't be read. |
| `flags` | How many trial flags are registered. 0 when they couldn't be read. |
| `flags_waiting` | Trial flags waiting on a person: past expiry with no verdict, or within 2 days of it. |
| `waiting_flags` | `{key, state, days_left, expires_at, owner}` for each of them, needs a verdict first. |
| `flags_to_record` | Verdicts `/crow-record-decisions` would write now: not recorded in Corveil yet (on a flag's current trial or an earlier one), or recorded with a link still pending inside its 7-day retry window (**Phase 4**). |
| `flags_problem` | Why no trial flags were read, such as an older `crowd` with no `crow flag`, or `null`. It never fails the build. |

The page shows each page's title (linked), surface, last run, item count, waiting count, when its decisions were last read, and its session's name. Pages are grouped **Waiting on you** (most waiting first), **Nothing waiting**, and **Not counted**. The trial flags waiting on a person come first, under **Trial flags**. Local paths and session ids are left out of the page.

| Exit | Do |
|---|---|
| 0 | Publish (**Phase 2**). |
| 1, `step: pages` | The input wasn't `crow page list` output. Run `crow page list` and look at what it prints. |
| 2, `step: pages` | `crow page list` failed: `crowd` isn't running or can't be reached. Say so and stop. |
| 2, other | A usage or file error: the message says which. |

A failed `crow flag list` is not in this table: the build still exits 0 and says why in `flags_problem`.

## Phase 2: Publish

Before the **first** publish in a conversation, the `Artifact` tool may require a `quickstart` call (intent `other`), or loading the `artifact-design` skill. Do what it asks, then **publish the built page as it is**. It already meets the page contract: a title, theme tokens for light and dark, and phone width. It needs no capabilities: it reads no db and no user.

**First publish** (no `artifact-url` yet): call `Artifact` with:

- `file_path`: `{devRoot}/.claude/control-room/page.html`, absolute
- `icon`: `dashboard`
- `description`: one sentence, e.g. "Every decision page, its last run, and what waits on a person."

Write the returned URL to `{devRoot}/.claude/control-room/artifact-url`.

**Every later publish goes to the same URL.** In the same conversation, publish the same `file_path` again and omit `icon`. In a later conversation, `Artifact` `read` the URL from `artifact-url` first, then publish with `url` set to it. Never publish without `url` once `artifact-url` exists: that makes a second control room, and the operator's bookmark would go stale.

**Never register the control room itself** with `crow page register`. It isn't a decision page.

## Phase 3: Report

Tell the operator, in a few lines:

- The control room's URL. On the first publish, add that it is **private by default**, that the URL stays the same on every run, so they can bookmark it, and that they can share it from the page's **Share** menu.
- How many items wait on a person, and on which pages: a short table of the pages with `waiting` above 0 (title, waiting count, URL), most waiting first.
- Each entry in `problems`, with what to do: a moved or deleted page folder means the page's skill should publish again, or `crow page remove --url <url>` drops a page that is gone for good.
- Each entry in `waiting_flags`: its key, its owner, and whether it needs a verdict now or expires in `days_left` days. Name the verb that gives the verdict, `crow flag verdict <key> keep --note "…"` or `kill`, and that `kill` turns the flag off.
- `flags_problem`, when it isn't `null`, in one line.

Without the `Artifact` tool, give the same table for every page, from `pages.json`, and the waiting trial flags, then go on to **Phase 4**.

A scheduled run that finds nothing new still republishes (the "built" line and the counts move), and reports in one line.

## Phase 4: Record trial-flag verdicts

When `flags_to_record` is above 0, a verdict given with `crow flag verdict` isn't in Corveil yet, or one of its links is still pending and due a retry. Run the **`crow-flags` surface** of `/crow-record-decisions` (`${CLAUDE_SKILL_DIR}/../crow-record-decisions/SKILL.md`, section **The crow-flags surface**), with `--flags .claude/control-room/flags.json` from this build. It writes one Corveil Decision per verdict and marks it in `.claude/crow-flags/recorded.json`, so the next build counts it as recorded and a second run writes nothing new.

- With no Corveil MCP server, it records nothing and says so; the next run records the verdicts once the server is there. Say so in the report, in one line.
- This step never changes a flag, and a failure here never holds the publish.
- When `flags_to_record` is 0, skip it.

## Scheduling

The control room reads this machine's registry, so schedule it on this machine.

**A Crow Manager job (durable).** Add a daily job that targets this Manager (`$CROW_SESSION_ID`):

```bash
crow job add --name "Control room" --manager {manager_session_id} --daily-at 08:00 --prompt "/crow-control-room"
```

Pick a time after the loops it lists have run, such as 30 minutes after the daily brief. The job types the prompt into this Manager once it is idle, waits up to 30 minutes for a busy Manager, then skips that day. `crow job get --id <job-id>` lists each run under `runs`.

**A Manager cron (this session only).** In Claude Code, `CronCreate` a recurring run, for example `"23 */4 * * *"` with the prompt `/crow-control-room`. It fires only while the Manager is idle and expires after 7 days.

**Not a shared job.** Each machine keeps its own registry, and the registry isn't shared between machines. A shared job's run would list only the pages of whichever machine ran it. Run one control room per machine.

## Error Handling

| Error | Response |
|---|---|
| `build` → `crow page list failed` | `crowd` is down or unreachable. Say so; the last published control room stays as it was. |
| `flags_problem` → `crow flag list failed` | The page builds without trial flags. An older `crowd` has no `crow flag`: restart Crow after an upgrade. Otherwise say what it printed. |
| `build` → `the crow CLI is not on PATH` | Run the build from a Crow session, where `crow` is on `PATH`. |
| `build` → `the page URL file holds no http(s) URL` | `artifact-url` is damaged. Write the control room's URL on its one line, then build again. |
| `crow page list` → `is not a page registry` | `{devRoot}/.claude/pages.json` is damaged. Crow never writes over it. Move it aside, and the skills register their pages again on their next publish. |
| A page's `problem` says its items file is not found | The page's folder moved or was deleted. Publish it again from its skill, or `crow page remove --url <url>`. |
| A page is missing from the list | Its skill hasn't published on this machine since the registry shipped. Its next publish registers it, or register it by hand (**What the registry holds**). |
| `template must have exactly one line …` | The installed `page.html` is damaged. Restart Crow, or re-run the scaffold, to reinstall the skill. |
| A publish without `url` made a second control room | Tell the operator which URL is current, and write it to `artifact-url`. |
| The `Artifact` tool is missing | Report in chat (**Phase 3**). |
