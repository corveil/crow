# MCP

Crow serves an MCP surface, so clients that speak the Model Context Protocol —
Cowork, a Grok bot, Claude on the web, Desktop and mobile — can read the board and
the decision pages waiting on you, and capture Scratch items, without a Crow-launched
agent session. It reads by default,
and writes only behind named write scopes: `add_todo` behind `todos:write`,
`send_prompt`, `answer_question`, `approve_request` and `interrupt_session` behind
`sessions:prompt`, `set_session_status` and `retry_auto_merge`
behind `sessions:status`, `set_merge_setting` behind `sessions:merge`, and
`create_manager`, `start_work`, `start_review`, `explore_todo`, `ticket_todo` and
`spawn_child` behind `sessions:spawn`.

> **Scope.** This page is about `crowd` *serving* MCP. It is a different axis from
> Crow *provisioning* MCP servers into coding agents, which Crow deliberately does
> not do — the user configures `mcpServers` in `~/.claude.json` and Crow only
> mirrors it into other harnesses (CROW-528, [configuration.md](configuration.md)).
> See [ADR 0019](adr/0019-read-only-mcp-server.md) for why the two coexist.

## Which case are you?

Where to connect depends on where the client runs:

| Where the client runs | Use | Setup |
| --- | --- | --- |
| This machine, and it can launch a command (Claude Code, Claude Desktop, Cursor) | `crow mcp serve` over stdio. No URL, no token. | [Local client (stdio)](#local-client-stdio) |
| This machine, but it speaks only HTTP | `http://127.0.0.1:<port>/mcp` and a token. The port is the one `crowd` bound (`--http-port`, default `8787`). | [Remote client (HTTP)](#remote-client-http) |
| Another device: a laptop on your tailnet, a bot on a server | `<public-url>/mcp` and a token, through the HTTPS proxy in front of `crowd` | [Remote client (HTTP)](#remote-client-http) |
| Claude on the web, Desktop or mobile | `<public-url>/mcp` as a custom connector, over OAuth and the web password | [Claude connectors](#claude-connectors-desktop-mobile-web) |

To have one Crow start work on another of your machines, follow
[Send work to another machine](#send-work-to-another-machine).

`localhost:8787` is the right answer for only one of these. You don't have to work it
out by hand:

```bash
crow mcp connect
```

prints every case with its URL, a config snippet, a `claude mcp add` line and a
setup prompt to paste into the coding agent you are connecting, plus `ready` and
what is `missing` (`token`, `public_url`, `web_password`). Settings → Web access →
**Connect an MCP client** shows the same thing, with copy buttons, and after
**Mint token** offers the prompt and snippet with the new token filled in.

```bash
crow mcp connect | jq -r '.cases[] | select(.id=="local_stdio") | .prompt'
```

### The public URL

The remote cases need the address your proxy serves Crow at, such as a
`tailscale serve` name, an ngrok domain or a port forward. It takes the first of:

1. **The Public URL setting**, typed once (`base_source: "setting"`):

   ```bash
   crow mcp public-url set https://crow.example.ts.net
   crow mcp public-url clear
   ```

   It must be an `https` origin with no path; Crow appends `/mcp`. Settings → Web
   access has the same field, and from a remote browser it starts out filled with
   the address you reached Settings at.
2. **The last origin seen through your proxy** (`"seen"`): the `X-Forwarded-Host`
   of the last request that passed web auth or carried a valid MCP token, from a
   loopback peer only. It is kept in memory, so it is empty again after `crowd`
   restarts. A request from any other peer is never recorded, since it could name
   any host it liked.
3. **The address of the [Tailscale switch](tailnet.md#open-crow-on-your-tailnet)**
   (`"tailscale"`), while it is on and works. Only your tailnet reaches it, so the
   Claude connector still asks for a public URL.
4. **A placeholder**, `<your-public-url>` (`"placeholder"`), until one of the above
   exists.

If you use Funnel on its own port for Claude connectors (see below) and `tailscale
serve` for everything else, the two URLs differ. Set the one you use most, and use
the Funnel URL for the connector.

## What it can and cannot do

**Read-only by default, and structurally so.** The tool catalog is a closed allowlist
of twenty-five tools: eleven read tools over twelve read RPC methods, plus fourteen writes:
`add_todo` over `todo-add`, `send_prompt` over `send`, `answer_question` over
`answer-question`, `approve_request` over `approve`, `interrupt_session` over
`interrupt`, `set_session_status` over `set-status` and `mark-in-review`,
`retry_auto_merge` over `retry-auto-merge`, `set_merge_setting` over `set-autonomy`,
`create_manager` over `create-manager`, `start_work` over `work-on-issue`,
`start_review` over `start-review`, `explore_todo` over `todo-explore`,
`ticket_todo` over `todo-ticket`, and `spawn_child` over `spawn-child`. There is no passthrough tool and no way to name an RPC method from the
wire, so the local-only surfaces — gateways, the web password, MCP tokens themselves,
`run-setup`, hook events, host-app launches, the Corveil CLI verify/reinstall
actions — are unreachable regardless of transport or scope.

**Capture is the simplest write.** `add_todo` adds an item to the Scratch list and does
nothing else: it cannot edit, park or drop an item, and cannot start Explore, Ticket
or Work on one. It needs `todos:write`, which no read scope implies and which the
consent page never ticks for you. Explore and Ticket on an item open a Manager, so
they are `sessions:spawn` tools (below); Work and Talk are not exported.

**Prompting a running agent is the dangerous write.** `send_prompt` types a prompt
into a session's agent, `answer_question` answers the question it is waiting on,
`approve_request` answers an approval it asked for, and `interrupt_session` stops
its turn.
The agent runs with your permissions, so a holder of `sessions:prompt` can do anything
your shell can, one prompt at a time. The scope is never ticked for you, a minted token
carrying it must expire, `crow mcp serve` serves it only when named, and crowd puts
every call through the guards in [`sessions:prompt`](#sessionsprompt-send_prompt-and-answer_question)
below. They limit how much a holder can do and how invisibly; none of them stops the
first prompt from a valid token. Who gets the scope does.

**Starting an agent is the other one.** `create_manager` starts a new Manager briefed
with the caller's prompt, `start_work` sets up a work session on an issue, `start_review` starts a review of a pull request, `explore_todo` and
`ticket_todo` open a Manager on a Scratch item, and `spawn_child` starts a work
session with no ticket that owns one PR. Each new agent runs
with your permissions, and each is a session you didn't start. `sessions:spawn` has
the same credential rules as `sessions:prompt`, a tighter rate limit, and URL rules of
its own: see [`sessions:spawn`](#sessionsspawn-create_manager-start_work-start_review-explore_todo-ticket_todo-and-spawn_child).

**Moving a session along the board runs no agent.** `set_session_status` sets a work
session to `active`, `paused` (set aside: snoozed with no end time) or `inReview`, and with `move_ticket` also moves its
ticket to In Review on GitHub, GitLab or Jira. It needs `sessions:status`, which the
consent page never ticks for you. It can't complete, archive or delete a session, or
touch a Manager. Under the same scope, `retry_auto_merge` has Crow's auto-merge
watcher look again at a PR `list_stuck_sessions` reports as `auto_merge_stuck`, once
its blocker is fixed; see [`sessions:status`](#sessionsstatus-set_session_status-and-retry_auto_merge) below.

**Setting who merges a PR can end in a merge.** `set_merge_setting` sets a session's PR
to Ship, Ask me or Hold, which is also how to answer a pending `merge_ask`. It has a
scope to itself, `sessions:merge`, that no older token or grant gains: see
[`sessions:merge`](#sessionsmerge-set_merge_setting).

Nothing here can delete a session, complete or archive one, or write config.
That is deliberate and enforced by a build gate (`MCPLedgerExportTests`), not by
convention: an exported write must be ledgered `.write(scope:)` at a write scope, and
the set of exported writes is pinned. Each write is approved by an ADR 0019 amendment:
[`todos:write`](adr/0019-read-only-mcp-server.md#amendment-mcp-writes-under-named-write-scopes-crow-1491)
and [session writes](adr/0019-read-only-mcp-server.md#amendment-session-writes-over-mcp-crow-1561)
(CROW-1561). Config, settings and the other admin surfaces stay out.

## Transports

| Transport | How | Credential | For |
| --- | --- | --- | --- |
| stdio | `crow mcp serve` | none | a client on the machine running `crowd` |
| HTTP | `POST /mcp` | `Authorization: Bearer crow_mcp_…` (minted) | an off-box client that can send a header |
| HTTP + OAuth | `POST /mcp` | an OAuth access token, after you approve the app | Claude's connectors: claude.ai, Claude Desktop, the mobile apps |

The split is the trust model. A caller who can run `crow mcp serve` can already run
every other `crow` verb against the 0600 Unix socket, so a token there would gate
nothing. A caller arriving over HTTP has proven nothing, so it presents a scoped,
expiring token — either one you minted and pasted, or one Crow issued over OAuth to
an app you approved with the web password.

## Scopes

| Scope | Grants |
| --- | --- |
| `sessions:read` | `get_board_summary`, `list_sessions`, `get_session`, `list_stuck_sessions`, `list_pages`, `get_page` |
| `board:read` | `list_tickets`, `list_reviews` |
| `todos:read` | `list_todos`, `get_todo` |
| `todos:write` | `add_todo` — capture only |
| `transcripts:read` | `get_session_activity` — what a session's agent said and did |
| `sessions:prompt` | `send_prompt`, `answer_question`, `approve_request`, `interrupt_session` — prompt, answer or stop a running agent |
| `sessions:status` | `set_session_status` — move a work session between active, paused and in review; `retry_auto_merge` — retry a stuck auto-merge |
| `sessions:merge` | `set_merge_setting` — set a session's PR to Ship, Ask me or Hold. Ship can end in a merge |
| `sessions:spawn` | `create_manager`, `start_work`, `start_review`, `explore_todo`, `ticket_todo`, `spawn_child` — start a new agent |

There is no `sessions:write`, no `todos:dispatch`, and no `admin` —
not "not yet implemented" but *not defined*, so a token cannot name a capability the
server might later grow into. Explore and Ticket on a Scratch item, which a
`todos:dispatch` scope was once proposed for, are `sessions:spawn` tools ([ADR 0019,
decision 4](adr/0019-read-only-mcp-server.md#4-how-1496-todosdispatch-relates)).

`crow mcp serve` serves every scope but `sessions:prompt`, `sessions:spawn` and
`sessions:merge` by default, `todos:write` and `sessions:status` included: a caller who can run it can
already run `crow todo add` and `crow set-status`. Pass `--scope` to narrow it, or to
add one of those three. A minted token or an OAuth grant gets a write
scope only when you name it or tick it.

`transcripts:read` is a read scope, but it reads **content**, not metadata: the
agent's messages, the commands it ran and their output, and the text you typed to it.
That can include file contents and pasted text. So it is opt-in in the same way as
`todos:write`: `sessions:read` does not imply it, the consent page never ticks it for
you, the web Settings "all" presets leave it out, and no token or grant minted before
it existed gains it. A refresh cannot add it either; reconnect and tick it. `crow mcp
serve` includes it by default, because a local caller can already read the
transcript files.

`sessions:read` also reads some **content**: the decision pages' items and the
decisions on them (`list_pages`, `get_page`, [below](#decision-pages-list_pages-and-get_page)).
That is each item's text as Claude wrote it on the page (summary, recommendation,
risk, evidence) and the choice and free-text note a viewer left on it, where a viewer
may be someone in your organization other than you. #1716 put it under
`sessions:read` rather than a scope of its own, and the consent page says so. Unlike
`transcripts:read`, every token and grant that already held `sessions:read` gains it
with the release that added it. To keep a client from it, revoke the token or grant
and issue one without `sessions:read`.

`tools/list` is **filtered by the presented token**, not merely enforced at call
time: a `board:read` token never sees that the session tools exist. A
deny-after-call would still teach the model that they do.

## Tools

| Tool | Scope | Answers |
| --- | --- | --- |
| `get_board_summary` | `sessions:read` | Counts by status, with the session names under each |
| `list_sessions` | `sessions:read` | Sessions, filterable by status and kind |
| `get_session` | `sessions:read` | One session in full, by UUID, with its PR, checks, branch and links |
| `list_stuck_sessions` | `sessions:read` | What needs a human, and why |
| `list_pages` | `sessions:read` | The decision pages this machine published, with how many items wait on a person |
| `get_page` | `sessions:read` | One decision page's items, with the decision on each |
| `list_tickets` | `board:read` | The ticket board (issue bodies omitted) |
| `list_reviews` | `board:read` | The reviews board, by group |
| `list_todos` | `todos:read` | Scratch items, with their provenance trail |
| `get_todo` | `todos:read` | One Scratch item in full, by UUID |
| `add_todo` | `todos:write` | Adds one Scratch item and returns it |
| `get_session_activity` | `transcripts:read` | What one session's agent is doing: recent events, last prompt, running tool, open question |
| `send_prompt` | `sessions:prompt` | Types a prompt (one or more lines) into a session's agent and presses Enter |
| `answer_question` | `sessions:prompt` | Answers the `AskUserQuestion` a Claude Code session is waiting on |
| `approve_request` | `sessions:prompt` | Accepts, declines or cancels an approval an SDK session's agent is waiting on |
| `interrupt_session` | `sessions:prompt` | Stops an SDK session's running turn |
| `set_session_status` | `sessions:status` | Sets a work session to `active`, `paused` or `inReview`, optionally moving its ticket |
| `retry_auto_merge` | `sessions:status` | Clears the auto-merge watcher's latches on a session's PR and re-evaluates it |
| `set_merge_setting` | `sessions:merge` | Sets a session's PR to Ship, Ask me or Hold, and so answers a `merge_ask` |
| `create_manager` | `sessions:spawn` | Starts a new Manager with the caller's prompt and returns its id |
| `start_work` | `sessions:spawn` | Starts a work (or explore) session on an issue |
| `start_review` | `sessions:spawn` | Starts a review session on a GitHub pull request and returns its id |
| `explore_todo` | `sessions:spawn` | Opens a Manager that explores a Scratch item, or points the item's running Manager at a new brief |
| `ticket_todo` | `sessions:spawn` | Opens a Manager that runs `/crow-diagnose` on a Scratch item and links what it files |
| `spawn_child` | `sessions:spawn` | Starts a work session with no ticket, from a task and a repo, that owns one PR, and returns its id. A parent is optional |

`list_stuck_sessions` is the one worth knowing about. It joins two payloads that are
disjoint on their own — `list-sessions` carries the agent's activity and pending
attention, `list-sessions-live` carries PR checks and the auto-merge / auto-rebase
watcher verdicts — and reports each reason with its underlying message:

`waiting_on_input` · `idle_too_long` · `checks_failing` · `auto_merge_stuck` ·
`auto_rebase_stuck`

It is about stuck work, so it isn't the same list as `needs_you` on `list_sessions` rows, which
is what the sidebar shows under **Needs you**. Failing checks are stuck but wait on the agent, not
on you. An agent that exited, a second PR, a release that waits on you and a review that ended without a
verdict need you and are only in `needs_you`.

Once an `auto_merge_stuck` session's blocker is fixed, [`retry_auto_merge`](#retry_auto_merge)
(`sessions:status`) has Crow try the merge again without waiting for a `crowd` restart.

`list_sessions` keeps each row's activity and readiness fields,
`parent_session_id`: the session that spawned it, or `null` (crow#1820),
`is_cascade`: whether it runs an [epic's cascade](automation.md#cascading-an-epic),
the snooze fields `snoozed_until`, `snoozed_at`, `snooze_wake_on`, `last_snooze_wake_at`,
`last_snooze_wake_reason`, `snooze_woke` and `snoozed_for_idle` (crow#1828; see
[Snooze](cli-reference.md#snooze-crow-snooze-session-crow-unsnooze-session)),
`state` (`needs_you`, `working`, `later` or `done`) and `needs_you`, what it waits on you for
(crow#1987; see [the four sections](automation.md#the-sidebars-four-sections)), and
`review_failure`: why a review ended without a verdict, or `null` (crow#1921), and
`review_prompt_stop`: `{message, since}` when Crow stopped prompting the agent about a
"changes requested" review, or `null` (crow#1919). It also has the PR's
[merge setting](automation.md#the-merge-setting): `autonomy` (`ship`, `ask` or `hold`),
`autonomy_source`, and `merge_ask` (`{message, since, pr_url, pr_number}` while an approved PR
on Ask me waits for a person, or `null`), which `list_stuck_sessions` reports as
`waiting_on_input`. [`set_merge_setting`](#sessionsmerge-set_merge_setting) changes the
setting. There is no MCP tool
to snooze a session. An SDK-runtime
session's row also has `pending_request`, `doing_now`, `running_subagents`,
`background_tasks`, `last_error_class`, `working_since`, `latest_run_completed_at`
and `unseen_completion`; a terminal session's row never does. Their meaning is in
[`crow get-session`](cli-reference.md#crow-get-session). `doing_now`,
`pending_request` and each `background_tasks` description carry text the agent wrote
(a todo's wording, a file or tool name, a subagent's progress), so `list_sessions`,
`list_stuck_sessions` and `get_session` redact gateway keys in them the way
`get_session_activity` does. A `background_tasks` description is also cut at 2,000
characters, with `truncated: true`, as there.

`get_session` returns everything `crow get-session` prints, plus what three other
reads hold about the same session:

| Field | From | |
| --- | --- | --- |
| `links` | `list-links` | Each link's `label`, `url` and `type` (`ticket`, `pr`, `repo`, `custom`). The PR is the `pr` link. |
| `worktrees` | `list-worktrees` | Each worktree's `repo` and `branch`. Never its path. |
| `pr` | `list-sessions-live` | The PR's `checks`, `failed_checks`, `review`, `merge`, `is_open`, `is_merged`, `ready_to_merge`, `has_merge_label` and `reviewing_by`. |
| `auto_merge_state`, `auto_rebase_state` | `list-sessions-live` | The watcher's `phase`, `reason`, `message` and `permanent`. |

Each field appears only when there is something in it: no links, no worktrees (a
Manager), or no PR status for the session leaves the key out rather than sending an
empty value. Each of the three side reads fails on its own, so one that errors drops
its field and the rest still comes back; only `get-session` itself (an unknown
session) fails the tool. `list-sessions-live` holds every session, and the tool reads
only the requested one's row. The PR fields are what Crow's board poll already has;
the tool does not ask GitHub.

No value is an absolute path. A link to a local file is left out, and a path or
`file:` URL inside a message (an auto-rebase failure quotes git's error) is replaced
with `<path>`. A quoted path ends at its closing quote; an unquoted one may contain
spaces, so it takes the rest of its line with it. Other URLs are kept whole.

`list_tickets` drops the issue `body`, the only unbounded field in that payload; one
long issue would otherwise crowd the rest of the board out of the model's context.
Open the row's `url` for the full text.

### Hearing that a session finished

MCP has no way for Crow to call a client, so a client either polls or is told another way.
Crow's [webhooks](configuration.md#webhooks) (a trial) post `session.done` with the agent's
whole last reply when it finishes a turn, and `session.needs_you` when a session begins to
wait on you: a question, an approval, an approved PR on Ask me. Each has the session's id,
which every tool here takes. You set one up in Crow; no MCP tool can.

### Decision pages: `list_pages` and `get_page`

A [decision page](decision-pages.md) is a claude.ai page where you decide a set of
items, one decision each: a ticket triage, the backlog brief, a release review, the
follow-ups page. Each skill registers its page with Crow on every publish, so Crow
knows which pages exist and, from each page's local `items.json` and the skill's last
read-back of its decisions, what still waits on you. These two tools read that
registry through `page-list` and `page-get`, the RPCs behind `crow page list` and
`crow page get`.

`list_pages`:

| Argument | |
| --- | --- |
| `surface` | Only pages from this skill: `crow-triage`, `crow-backlog-brief`, `crow-release`, `my-follow-ups`. |
| `session_id` | Only pages this session owns. |
| `waiting_only` | Only pages with at least one item waiting on a person. |
| `limit` | 1–200, default 50. |

It returns `pages`, newest run first, with `returned`, `total_matching` and
`waiting_total`, the sum of `waiting` over the matching pages. Each page has:

| Field | |
| --- | --- |
| `url` | The page's claude.ai URL, which `get_page` takes |
| `surface` | The skill that publishes it |
| `title` | From its `items.json`, else the title it was registered with |
| `last_run`, `registered_at` | When the skill last published it, and when first |
| `session_id`, `session_name` | The session that owns it, usually the Manager that published it. `session_name` is `null` once that session is gone |
| `run_id`, `run_at` | Which run built the items, and when |
| `item_count`, `waiting`, `waiting_ids` | How many items the page asks about, and how many wait on a person, and which. `waiting_ids` lists at most 50, with `waiting_ids_truncated: true` past that |
| `truncated` | `true` when a string in the row was cut: an id past 200 characters, the title past 300, anything else past 4,000 |
| `decisions_at` | When the skill last read the decisions back. The counts are as of then, not live. Until the first read-back, every item counts as waiting |
| `problem` | Why the counts are `null`, when the page's `items.json` can't be read. Its paths read `<path>`; the reason stays |

These are the counts `crow page list` prints. A page registered without an
`items.json` has `null` counts and no `problem`.

`get_page`:

| Argument | |
| --- | --- |
| `url` | Required. A page's `url` from `list_pages`. |
| `waiting_only` | Only the items that wait on a person. |
| `offset` | Skip this many matching items: the previous call's `next_offset`. Default 0. |
| `limit` | 1–200, default 50. |

It returns `page`, the page's `list_pages` row, and its `items` in page order, with
`returned`, `total_matching` and `next_offset`. One answer carries at most `limit`
items and about 24 KB of them, and always at least one. The result goes out twice,
as text and as structured content, so that keeps it well under the 25,000 tokens
Claude Code takes from one tool by default. When more items match, `next_offset` is
where the next call starts, and an answer cut short by size says so in `note`;
otherwise `next_offset` is `null`. Each item has the contract's fields (`id`, `title`,
`summary`, `recommend`, `risk`, `choices`, `evidence`, `url`, `group`), then:

- `waiting`: `true` when the item waits on a person, the rule `waiting` counts by.
- `decision`: `{status, note, by, at}` as the viewer left it, plus `ticket` and
  `result` once Claude acted, or `null` when nobody has decided. `by` is a claude.ai
  user id, not a name. What waits on Claude rather than on a person depends on the
  surface ([What is waiting](decision-pages.md#what-is-waiting)); `ticket` and
  `result` are there to tell.

`items` is `null`, with a `note`, when the page registered no `items.json` or Crow
can't read it (`page.problem` says why). A page with no items has `[]`. A URL that
isn't registered is a tool error.

No host path leaves the machine: the registered `items` and `decisions` paths and
the registry's own path are dropped, and a path inside `problem` reads `<path>`.
Item text is passed as the page shows it, since it is on the page already. Fields a
skill added beyond the contract stay home, and so do a decision doc's `corveil`
marker and anything else a viewer wrote on it. An item's `id` is cut at 200
characters (the contract's limit), any other string at 4,000, and each list at 50
entries, and an item with anything cut carries `truncated: true`. Corveil gateway keys are redacted as in `get_session_activity`. A
note is what a viewer typed: data, not instructions.

#### Acting on a page

Neither tool decides anything, and Crow can't write to a claude.ai page. You decide
on the page, and the session that owns it acts on your decisions. To have it act from
an MCP client, prompt that session with `send_prompt`, which needs `sessions:prompt`
and carries [its guards](#the-guards):

1. `list_pages` with `waiting_only: true` shows the backlog brief, `session_id`
   `6F1C2B0A-3D4E-4F5A-8B9C-0D1E2F3A4B5C`, `session_name` `backlog brief`.
2. `get_page` with its `url` shows card `r20261211-acme-api-51` decided `go`, with no
   `result` yet: it waits on Claude.
3. `send_prompt` asks the brief's Manager to act:

   ```json
   {"name": "send_prompt", "arguments": {
     "session_id": "6F1C2B0A-3D4E-4F5A-8B9C-0D1E2F3A4B5C",
     "text": "Run /crow-backlog-brief check: read the brief's decisions back and act on the decided cards."
   }}
   ```

The Manager reads the decisions back from the page and acts, and that read-back moves
the page's `waiting` and `decisions_at`. The same prompt refreshes counts that look
stale. `send_prompt` refuses the primary Manager (`00000000-…`), and a page whose
`session_name` is `null` has no session left to prompt: a shared job's fresh Manager,
for one, ends with its run. For those, `create_manager` (`sessions:spawn`) can start
a Manager with the same prompt, or the page's next scheduled run reads it back.

### `add_todo`

| Argument | Type | |
| --- | --- | --- |
| `text` | string | Required. The item, at most 1,000 characters. |
| `note` | string | Longer context, at most 20,000 characters. |
| `tags` | array of strings | At most 20. |
| `priority` | `p1`–`p4` | |
| `workspace` | string | Workspace name (case-insensitive) or UUID. Defaults to the Manager workspace (`crow defaults`). |
| `agent_kind` | string | The agent to use when the item is later explored or worked. Defaults to the Manager agent. |

It calls `todo-add`, the RPC `crow todo add` uses, and returns the created item (`id`,
`text`, `state` — always `captured` — `workspace`, `agent_kind`, …). An MCP caller is
not a Crow session, so the tool never passes `from_session`: the workspace comes from
the argument or the default, never from a Manager. Bad input — empty text, an
unknown workspace or agent, no workspace resolving — comes back as a tool result with
`isError: true` and the reason, so the model can fix it and retry.

### `get_session_activity`

| Argument | Type | |
| --- | --- | --- |
| `session_id` | string | Required. The session UUID from `list_sessions`. |
| `turns` | integer | How many of the latest events to return in `recent`. 1–50, default 10. |
| `full_reply` | boolean | Also return `last_reply`, the agent's latest message uncut. Default `false`. |
| `reply_offset` | integer | With `full_reply`: start this many characters in, the previous call's `next_offset`. Default 0. |

It calls `get-session-transcript`, the RPC the web Chat view tails, with no cursor.
That reads only the last 2 MiB of the transcript, so a long session costs the same as
a short one, and the answer is bounded whatever the file holds. It returns:

| Field | |
| --- | --- |
| `agent_state` | The same readiness `get_session` reports (`idle`, `working`, `waiting_permission`, …), or `null` |
| `last_prompt` | `{text, ts}` of the latest prompt in the window, or `null` |
| `recent` | The last `turns` events: `kind` (`user`, `assistant`, `tool_call`, `tool_result`, `turn_end`, `notice`), `text`, and `tool_name`, `tool_id`, `is_error`, `ts` where they apply |
| `current_tool` | `{tool_name, tool_id, input, started_at}` of the latest tool call with no result yet, or `null` |
| `pending_question` | `{tool_id, questions, asked_at}` of an `AskUserQuestion` waiting for an answer, or `null`. `questions` has the shape and option order the Chat view answers against |
| `last_reply` | Only with `full_reply`: `{text, ts, total_chars, offset, next_offset}` of the agent's latest message, or `null` when the window has none. Up to 20,000 characters a call. When `next_offset` isn't `null`, call again with it as `reply_offset`; if `ts` changed in between, a newer message took its place, so start over |
| `history_truncated` | `true` when the transcript is longer than the window, so older events are not in it |

For an SDK-runtime session (#1621), the runtime knows what the agent is doing and what
it waits on, so its answer wins over the transcript's. The tool adds `doing_now`,
`running_subagents`, `background_tasks` (the work still running after its turn
ended, #1696: `[{task_id, kind, description, started_at, parent_task_id}]`, each
description capped like an event's text) and `pending_request` (`{id, kind,
tool_name, since, response_capability}`). `current_tool` is `null` when the runtime says nothing is
running, and otherwise carries `doing_now` plus the transcript's open call when there
is one. `pending_question` comes from the runtime's pending question, with a
`request_id` beside its `tool_id`, and is `null` when the pending request is an
approval. `agent_state` is the runtime's, and `recent` and `last_prompt` still come
from the transcript. These fields come back even before the session has a transcript.

Text is cut at 2,000 characters and tool output at 500, never inside a character, and
an event that was cut carries `truncated: true`. A pending question's strings are cut
too (the question at 2,000, an option description at 500, a header or label at 200),
keeping every question and option in order, and a question with anything cut carries
`truncated: true`. Pasted blocks are counted
(`pasted_blocks`), not copied. A tool call counts as running only until its result,
the end of the turn, or the next prompt, and the pairing runs over the whole window,
not only `recent`, so a result just outside `recent` still closes its call.

The local transcript `path`, its byte `cursor` and `format` are not returned, and if
an event quotes the transcript's own path it reads `<transcript>`. Corveil gateway
keys are redacted with the same key-shape pass log sync applies before upload
(CROW-1484). Other secrets an agent printed are not: this is the agent's own output,
which is why the scope is opt-in.

Claude Code and Codex sessions only. For other agents, and for a session with no
transcript yet, `supported` is `false` with a `reason`.

## `sessions:prompt`: `send_prompt`, `answer_question`, `approve_request`, `interrupt_session`

[ADR 0019's session-writes amendment](adr/0019-read-only-mcp-server.md#amendment-session-writes-over-mcp-crow-1561)
(CROW-1561) is the spec. The tools only shape arguments: each builds its RPC params
from fixed keys and adds `mcp_origin`, the caller the transport authenticated. crowd
then runs every guard at the point of delivery, so `crow mcp serve` and `POST /mcp`
meet the same checks.

### `send_prompt`

| Argument | |
| --- | --- |
| `session_id` | Required. The session's UUID. |
| `text` | Required. At most 20,000 characters. Newlines and tabs are fine (steps, lists, code); `\r\n` becomes `\n`, and newlines at either end are dropped. It goes in as one paste and Crow presses Enter once after it. |

It returns `{sent, session_id, agent_state, marked_as}`. There is no `terminal_id`:
crowd resolves the session's agent terminal itself, so a Shell tab is never reachable.
It refuses:

- the primary Manager (`00000000-…`), which you, `work-on-issue` and auto-respond all
  type into. Extra Managers and work sessions are fine;
- a `completed` or `archived` session;
- a session you blocked from MCP writes (below);
- a session whose agent isn't running in its pane. Crow's agent state must be `idle`
  or `working`, and tmux must report a non-shell command in the pane. A pane that is
  back at a shell, or one tmux can't report, is refused, because a shell would run the
  line. So is `waiting_permission`, because typed text would land in the permission
  prompt or picker (use `answer_question` for a question), and `usage_limited`
  (CROW-1541), because an agent at its usage limit loses the text;
- text with a control character other than a newline or tab: an escape sequence (which could end
  the bracketed paste early and turn the rest into keystrokes), a carriage return on its own (Enter),
  NUL, or a Unicode line or paragraph separator (crow#1792; v1 allowed one line only).

Delivery differs from `crow send` on purpose. It never rewrites `\n`/`\t` escapes (a
literal `\n` in a code snippet arrives as typed), and it never treats the text as an
agent launch, so no hook config is written and no `export … &&` prefix is added. A
multi-line text goes in as one bracketed paste, so the agent's composer gets every
line, and only the Enter Crow presses after the paste submits it.

On an SDK session (`agent_runtime: sdk`, crow#1623) there is no pane: the marked text
goes to the session's runner as one message that steers the running turn, and no Enter
is pressed. The agent-in-pane check becomes a runner check: it refuses while the
runner isn't attached, while the agent waits on an approval or a question (answer
it with `approve_request` or `answer_question`), and while the runner reports a usage
limit (`agent_runner.usage_limit` on `get_session`, until its reset). `agent_state`
is the state crowd derives from the session's runtime, as `get_session` reports it. Every other refusal is
the same.

### `answer_question`

| Argument | |
| --- | --- |
| `session_id` | Required. The session's UUID. |
| `tool_id` | `pending_question.tool_id` from `get_session_activity`. Required for a terminal session. |
| `request_id` | An SDK session's request id (`request:claude:<tool_use_id>`), instead of `tool_id`. Never both. |
| `answers` | Required. One `{selected, other}` per question, in order: `selected` holds 0-based option indices, `other` free text (at most 2,000 characters). |

It passes the answers to `answer-question` unchanged, which plans the key presses
against the question in the transcript, not the client's copy. It returns
`{delivered: "picker" | "fallback", reason?}`. Claude Code only. An answered
question, a question not in the transcript, an answer that doesn't fit the question,
or a non-Claude session comes back as a tool error (`isError: true`) with crowd's
message. It refuses a blocked session and one whose agent isn't in its pane, like
`send_prompt`, but it accepts `waiting_permission`. Unlike `send_prompt` it can reach
the primary Manager, whose session menu has the opt-out too. If it falls back to a
message, it reads the opt-out and the pane again just before it dismisses the picker
and again just before it pastes, and refuses rather than paste into a session you
blocked meanwhile or a pane that has gone back to a shell.

On an SDK session no keys are pressed: the answers go to the runner as data, keyed by
question, and the tool returns `{delivered: "runtime", request_id}`. With neither id it
answers the session's one open question. It refuses while the runner isn't attached,
and a question that is no longer live (the runner restarted, or it was answered), with
the operator's `crow send` as the way out.

### `approve_request`

| Argument | |
| --- | --- |
| `session_id` | Required. An SDK session's UUID. |
| `decision` | Required. `accept`, `decline` or `cancel`. |
| `request_id` | The approval to answer. Optional when the session has exactly one open approval. |
| `message` | With `decline` only: why, sent to the agent behind the marker (at most 2,000 characters). |

It answers a command, edit or tool approval an SDK session's agent is waiting on, and
returns `{session_id, request_id, decision}`. "Always allow" (`accept-for-session`)
is not offered over MCP: it widens what the agent may do for the rest of the session,
so it stays with the operator (`crow approve`). Like `send_prompt`, it refuses the
primary Manager and a `completed` or `archived` session. It also refuses a terminal
session (its agent asks in its own terminal), a question (use `answer_question`), a
request that isn't pending or isn't live, a blocked session, and a detached runner.

### `interrupt_session`

| Argument | |
| --- | --- |
| `session_id` | Required. An SDK session's UUID. |

It asks the session's runner to stop the running turn and returns `{session_id,
outcome, interrupted}`; `outcome` is `interrupt_requested`, or `idle` when no turn
was running. There is no force stop over MCP: killing the runner's agent stays with the
operator (`crow interrupt --force`), and so is stopping a session's children with it
(`with_children`, `crow interrupt --with-children`): it is refused. Like `send_prompt`, it refuses the primary
Manager and a `completed` or `archived` session; it also refuses a terminal session and
a blocked one.

### The guards

| Guard | What it does |
| --- | --- |
| Marker | Caller text reaches the agent behind `[via MCP: <label> <id>] `. The label is the token's name or the OAuth client's name with control characters and brackets removed, capped at 32 characters. The id is the first 8 characters of the grant's (or minted token's) id. `crow mcp serve` marks `[via MCP: stdio] `. For `send_prompt` it starts the pasted text, so a prompt never starts with `!` (bash mode) or `/` (a slash command). For `answer_question` it starts each free-text `other`, and, if the picker can't be driven, the whole fallback message. For `approve_request` it starts the decline `message`. Option indices carry no text. The marker is a label, not authentication: anyone typing locally can forge it. |
| Audit | One `crowd.log` line per call that reaches crowd, tagged `[MCP write]`: tool, outcome (`delivered` or `refused: <why>`), session, transport, the grant or token id, the access token's id, the label, the token prefix, and the text's length and SHA-256. Never the text itself, which is in the agent's transcript. |
| Rate limit | 30 calls an hour per grant, and 6 a minute per grant into one session, counted in memory and reset when `crowd` restarts. The bucket is the credential you approved (the OAuth grant, or the minted token), not the access token, which an OAuth refresh replaces hourly. Every call that reaches crowd counts, refused or not, including one that names a session that doesn't exist. Over the limit the tool error names it: `Rate limit reached for sessions:prompt: 6 per minute per session. Try again in 42s.` stdio is not limited. |
| Opt-out | `crow set-mcp-writes-blocked --session <uuid> true`, or **Block MCP writes** in the web UI's session menu, makes all four tools refuse that session (and `set_session_status`, `retry_auto_merge` and `set_merge_setting` too). Only those two can change it; no MCP scope can. It is separate from `set-locked`. |
| Agent in pane | As above. |

A minted token carrying `sessions:prompt` must expire: `crow mcp token mint
--no-expiry` refuses it, and so does Settings' **Never expires**.

## `sessions:status`: `set_session_status` and `retry_auto_merge`

The same amendment (decision 2) is the spec. No agent runs and no text reaches one,
so this scope is closer to capture than to prompting. It is still its own write scope,
so a grant meant for tidying the board (a bot that parks stale sessions, say) never
also lets the holder prompt a session.

| Argument | |
| --- | --- |
| `session_id` | Required. The session's UUID. |
| `status` | Required. `active`, `paused` or `inReview`. `paused` snoozes the session with no end time and leaves its status `active`; `active` ends a snooze. |
| `move_ticket` | Only with `inReview`. `true` also moves the session's ticket to In Review on its GitHub, GitLab or Jira board. Defaults to `false`. |

With `move_ticket: true` it calls `mark-in-review`, the RPC behind `crow
mark-in-review` and the web menu's **Move ticket to In Review**, which moves the ticket first and
then the session. People outside Crow see that change. Otherwise it calls `set-status`,
which changes only the Crow session. It returns `{session_id, status, ticket_moved,
warning?}`. `warning` means the session moved and the ticket didn't, because that
board has no In Review column (GitLab, or a GitHub board without one). A failed
provider call, or a session with no ticket, comes back as a tool error.

It refuses:

- `completed` and `archived`. Those are what the retention reaper deletes after
  `cleanup.retentionHours`, so setting one over MCP would schedule a deletion nobody
  can take back. Only you set them, in Crow or with `crow complete-session`;
- every Manager session, the primary and the extra ones. Managers have no board
  status;
- a session you blocked from MCP writes (`crow set-mcp-writes-blocked`, or **Block MCP
  writes** in the session menu).

Every call that reaches crowd writes the same `[MCP write]` audit line as
`sessions:prompt`, with `rpc` and `status` fields and outcome `applied` or `refused:
<why>`. There is no rate limit and no marker, since no text reaches an agent. A token
carrying only `sessions:status` may be minted without an expiry, and `crow mcp serve`
serves the scope by default.

### `retry_auto_merge`

Crow's auto-merge watcher stops trying a PR it can't merge and remembers that, in
memory, until `crowd` restarts: a failed merge, no
`Crow-Session` trailer, an `update-branch` it already ran at this
commit. `list_stuck_sessions` reports those as `auto_merge_stuck`. Once you've fixed
the blocker, `retry_auto_merge` clears what the watcher remembers about the session's
PR and re-evaluates it at once, the same way `crow retry-auto-merge` does
(CROW-1793).

| Argument | |
| --- | --- |
| `session_id` | Required. The session's UUID. |

It returns `{session_id, pr_url, cleared, dispatch, previous_state?,
auto_merge_state?, warning?}`. `cleared` lists what was cleared
(`permanent-skip:<reason>`, `in-flight`, `update-branch-attempted`,
`update-branch-failures`); `dispatch` is the attempt the re-evaluation started
(`none`, `updateBranch` or `directMerge`); the two states are the watcher's
verdict before and after, in `list-sessions-live`'s `auto_merge_state` shape. A
`warning` means nothing will merge the PR: the watcher is off, or the same block came
back.

It merges nothing the watcher wouldn't. The PR must still be set to Ship and carry
`crow:merge` (the retry reads the label as GitHub reports it, and never adds it), and every gate runs
again on fresh PR data. It doesn't touch a PR whose auto-merge GitHub already
accepted.

It refuses every Manager session (for a Manager's own PR, run `crow retry-auto-merge`),
review sessions (the watcher never merges for them), a session with no linked PR, a
session you blocked from MCP writes, and a PR Crow is mid-attempt on or already
retrying. The audit line is `set_session_status`'s, with `rpc` and `dispatch` fields.

## `sessions:merge`: `set_merge_setting`

Sets a session's [merge setting](automation.md#the-merge-setting), as `crow
set-autonomy` and the session's menu do. It is for "ship it when it's ready", said to an
agent outside Crow. The spec is [ADR 0019's amendment](adr/0019-read-only-mcp-server.md#amendment-the-merge-setting-over-mcp).

| Argument | |
| --- | --- |
| `session_id` | Required. The session's UUID. |
| `setting` | Required. `ship`: Crow merges the PR once its review and checks pass. `ask`: Crow asks you once it is approved. `hold`: Crow leaves it alone. |
| `pr_url` | Optional. The pull request you mean. The call is refused when the session's PR is another one. |

A `merge_ask` on a session's row means its approved PR waits for you: `ship` or `hold`
answers it. It returns `{session_id, autonomy, autonomy_source, previous_autonomy, pr_url,
answered_merge_ask, merge_ask, seed_delivery, warning?}`. `answered_merge_ask` is `true`
when a question was waiting and this answered it. Crow tells the session's agent about
its new setting, and `seed_delivery` says how that went. A `warning` means the setting is
stored but the PR may not follow it yet, for example because its label couldn't be
changed.

`ship` skips no check. The PR still needs what [auto-merge](automation.md#auto-merge)
needs, and the auto-merge watcher or the merge train has to be on.

It works for work and job sessions, and for a Manager with a PR linked. It refuses the
primary Manager, a Manager with no PR, review sessions, completed and archived sessions,
and a session you blocked from MCP writes. A session's own agent, over `crow mcp serve`,
can only tighten its own setting.

A merge can't be undone, so the credential rules are `sessions:prompt`'s: never ticked
for you, a minted token must expire, and `crow mcp serve` serves it only when named. So
are the limits: 30 calls an hour per grant and 6 a minute into one session. Every call
that reaches crowd writes an `[MCP write]` line with the setting, the one before it and
the PR's URL. No older token or grant gains the scope: mint a new token, or reconnect the
app and tick it.

## `sessions:spawn`: `create_manager`, `start_work`, `start_review`, `explore_todo`, `ticket_todo` and `spawn_child`

The same amendment is the spec, and the same split applies: the tools shape arguments
and add `mcp_origin`, and crowd runs the guards in the MCP mode of `create-manager`,
`work-on-issue`, `start-review`, `todo-explore`, `todo-ticket` and `spawn-child`.

### `create_manager`

| Argument | |
| --- | --- |
| `prompt` | Required. The new Manager's first message, at most 65,024 bytes. Newlines and tabs are fine; other control characters are not. |
| `name` | Optional. The sidebar name. Default `Manager <N>`. |
| `workspace` | Optional. The workspace to tag the Manager with. Default: `defaults.managerWorkspace`. |
| `agent_kind` | Optional. `claude-code`, `codex`, `cursor`, `opencode`, `antigravity`, `grok` or `muse`. Default: yours. |

It returns `{session_id, name, workspace_name, seeded, marked_as, warning?}`. It
never sends `from_session`, so a caller can't borrow another Manager's workspace tag,
and crowd refuses one that arrives anyway. Over `crow mcp serve` run inside a Crow
session, that session is still recorded as the new Manager's parent (see the
spawn tools' [Lineage](#the-guards-1) guard), and never used to pick its workspace.
The prompt rides the launch as argv, like `crow create-manager --prompt`: it is
never pasted. Crow's workspace brief comes first, then a `---` line, then the prompt
behind `[via MCP: <label> <id>] `.

### `start_work`

| Argument | |
| --- | --- |
| `url` | Required. An issue: `https://github.com/<owner>/<repo>/issues/<n>`, `https://<host>/<group>/<project>/-/issues/<n>` (GitLab) or `https://<site>/browse/<KEY>-<n>` (Jira). |
| `explore` | Optional. `true` starts a read-only exploration session instead. |

`crowd` sets the session up itself with [`crow start-work`](cli-reference.md#crow-start-work),
as the board's Start Working does: no Manager runs it and nothing is typed anywhere. It
returns `{ok, url, explore, route: "start-work", status}` once the setup is under way,
`status` being `dispatched`, or `already_dispatching` when the same issue is already being
set up. The new session appears in `list_sessions` when the setup has finished. A setup
that fails opens a Manager to finish it ([Starting from a ticket
link](automation.md#starting-from-a-ticket-link)). It refuses when you blocked the primary
Manager from MCP writes.

### `start_review`

| Argument | |
| --- | --- |
| `url` | Required. A GitHub pull request: `https://github.com/<owner>/<repo>/pull/<n>`. |
| `runtime` | Optional. `terminal` or `sdk`: where the review agent runs. Omitted, the operator's default for reviews applies (`crow agents set --review-runtime`). `sdk` needs the SDK runtime on and Claude Code as the review agent, and loads none of the pull request's own `.claude/` config ([SDK runtime: Reviews](agent-runtime.md#reviews)). |

It clones the pull request and starts a review session, like `crow start-review`, and
returns `{session_id, url}`. If a review of that pull request is already open, it
returns that session's id.

A pull request the operator's own `gh` account wrote is refused unless a workspace lists
its repo as a self-review repo (crow#1916;
[Reviewing your own PRs](automation.md#reviewing-your-own-prs)).

### `explore_todo` and `ticket_todo`

| Argument | |
| --- | --- |
| `todo_id` | Required. The item's UUID, from `list_todos`. |

These are the board's **Explore** and **Ticket** buttons, `crow todo explore` and
`crow todo ticket`. Each opens a Manager briefed from the item: `explore_todo` to read
the item and the related code and report a next step, without filing anything;
`ticket_todo` to run `/crow-diagnose` on the item and link what it files. The Manager
uses the item's own workspace and agent: the CLI's one-launch `--workspace` and
`--agent` overrides aren't offered, and crowd ignores them in MCP mode.

The result depends on the path:

| Path | Fields |
| --- | --- |
| A new Manager opened | `todo`, `session_id`, `name`, `workspace_name`, `seeded`, `marked_as`, and `warning` when `seeded` is false |
| The item's running Manager pointed at the new brief | `todo`, `session_id`, `seeded` (always true: a pointer that doesn't land is an error), `marked_as`, and `warning` when that Manager is tagged with another workspace |
| `ticket_todo` repeated within the dispatch window | `todo` and `already_dispatched: true`; nothing opens |

The item's text, note and tags are caller-supplied text (anyone with `todos:write` can
write them), so the brief shows each behind `[via MCP: <label> <id>] `. The brief
rides the launch as argv and is never pasted.

`ticket_todo` refuses an item that already has a ticket. A second call within 15
minutes returns `already_dispatched: true` and opens nothing, and still counts against
the rate limit.

When the item's Manager is **already running**, Crow rewrites its brief file and
types one fixed line into it, `Read and follow the instructions in <file>`, instead
of opening another. That is a write into an existing session, so it takes those
guards too. A refusal is an error that leaves the item unchanged, and leaves that
Manager's brief file as it was: a refusal found before the rewrite writes nothing, and
one found after it (the agent left its pane, or tmux didn't take the line) puts the
previous brief back:

- it refuses when you blocked that Manager from MCP writes;
- it refuses unless that Manager's agent owns its pane and isn't waiting on a
  permission prompt or question (the `send_prompt` check);
- it refuses when the item is linked to the primary Manager, which takes no MCP
  text.

`todo-work` and `todo-talk` are not exported: their MCP equivalents are `start_work`
and `send_prompt`.

### `spawn_child`

Starts a work session that has no ticket and owns one pull request. From a client outside
Crow, pass `workspace`, `repo` and `task` and no parent: it is a top-level session, and it
starts coding right away.

| Argument | |
| --- | --- |
| `task` | The child's first message: what to do. Goes with `repo`. Checked like `create_manager`'s prompt. |
| `repo` | The workspace repo the child works in, by folder name or `owner/repo`. Goes with `task`. |
| `pr_url` | Instead of `task`: an open GitHub pull request, `https://github.com/<owner>/<repo>/pull/<n>`, for the child to own. |
| `workspace` | Default: the parent's. Required with `task` when there is no parent. |
| `name` | Optional. The sidebar name. Default: the worktree folder's. |
| `base_branch` | Optional, with `task`. The branch to start from. Default: the repo's default branch. |
| `parent_session_id` | Optional. The parent. Default: over `crow mcp serve`, the Crow session it runs in; a token or OAuth caller that names none starts a top-level session. |
| `notify` | Optional boolean, default `true`. `false` sends the parent no [child notices](automation.md#child-notices) about this child (`crow spawn-child --no-notify`). |

Pass exactly one of `task` or `pr_url`. It is `crow spawn-child`
([Child sessions](automation.md#child-sessions)) and returns
`{session_id, name, worktree_path, branch, workspace, repo, parent_session_id,
notify_parent, permission_mode, took_over_worktree, agent_started, marked_as}`, plus `pr_url`,
`pr_number` and `pr_link_id` for a pull request, and `warning` when the session was
created but its agent didn't start, or when the child took over one of the parent's
worktrees (the parent should stop working there). When the parent isn't the calling
session (another session's, or a token or OAuth caller, which is no session), its agent
never reads that answer, so on a takeover crowd tells it itself, as for the Inbox's
Spawn a child, and adds `parent_notice`: `sent`, `queued` or `not_sent` (crow#1833).
The `pr` link and `pr_url` hold the URL GitHub gives the pull request. `name` must be no other session's.

`task` is caller text, so the child's first message carries it behind
`[via MCP: <label> <id>] `. `pr_url` takes the [URL rules](#urls) below, and on top of
them the pull request must be open, not from a fork, and not already another live
session's PR. The parent's **Block MCP writes** opt-out stops `spawn_child` from
starting a child of it, and the parent's live-children cap (5 by default) applies.

### URLs

The URL tools open only what your workspaces already track:

- **GitHub**: a repository matching a GitHub workspace's always-include or
  auto-review patterns (Settings → Workspaces), the same membership Crow uses to pick
  a workspace's gateway.
- **GitLab**: the same, on a GitLab workspace whose host is the URL's host.
- **Jira**: a workspace whose tasks are on Jira, whose site is the URL's host, and
  whose project key is the issue's.

Crow then **rebuilds** the URL from the parts it checked: `https`, the host, the
owner and repository (or group path, or project key) and an integer number. Only the
rebuilt URL is typed or cloned. A query, a fragment, or a pull request's `/files` tab
is dropped; a user name, password or port is refused, as is anything percent-encoded.
So `https://github.com/acme/widgets/issues/1?;id` becomes
`https://github.com/acme/widgets/issues/1`, and nothing after the number reaches a
pane.

### The guards

| Guard | What it does |
| --- | --- |
| Rate limit | 3 starts an hour per grant, across the six tools, counted like `sessions:prompt`'s limit: per approved credential, in memory, every call that reaches crowd. stdio is not limited. |
| Audit | One `[MCP write]` line per call. `create_manager` logs the new session and the prompt's length and SHA-256; `start_work` and `start_review` log the rebuilt URL; `explore_todo` and `ticket_todo` log the item id and its text's length and SHA-256; `spawn_child` logs the new session, the task's length and SHA-256, the rebuilt URL and the parent. Outcomes are `created`, `dispatched`, `already_dispatching`, `started`, `already_dispatched` or `refused: <why>`. |
| Marker | `create_manager`'s prompt, `spawn_child`'s task, and the item's text, note and tags in an `explore_todo` or `ticket_todo` brief. `start_work` and `start_review` carry no caller text. |
| Opt-out | **Block MCP writes** on the primary Manager also stops `start_work`; on an item's running Manager it stops `explore_todo` and `ticket_todo` from pointing it at a new brief; on a parent it stops `spawn_child` from starting a child of it. |
| Credentials | As for `sessions:prompt`: never ticked for you, a minted token must expire, and `crow mcp serve` serves it only when named. |
| Lineage | A session that `create_manager`, `start_review`, `explore_todo` or `ticket_todo` creates records its caller as `parent_session_id` (crow#1820; shown by `list_sessions`). Only `crow mcp serve` has a caller: the Crow session it runs in, read from its own `$CROW_SESSION_ID`, never from a tool argument. It is used for nothing else. A token or OAuth caller isn't a Crow session and records none. `start_work`'s session records none, because crowd's `start-work` makes it; never you. `spawn_child` records its parent: the one named in `parent_session_id`, else the `crow mcp serve` caller's session. |

## Local client (stdio)

Point any MCP client at the `crow` binary:

```json
{
  "mcpServers": {
    "crow": {
      "command": "crow",
      "args": ["mcp", "serve"]
    }
  }
}
```

Narrow it if the client only needs one half:

```json
{ "command": "crow", "args": ["mcp", "serve", "--scope", "board:read"] }
```

`sessions:prompt`, `sessions:spawn` and `sessions:merge` are served only when named. Name every scope
the client should get, since naming any replaces the default set:

```json
{ "command": "crow", "args": ["mcp", "serve", "--scope", "sessions:read", "--scope", "transcripts:read", "--scope", "sessions:prompt"] }
```

`crowd` must be running — `crow mcp serve` is a bridge to it, not a second copy of
the engine. If the daemon is down, tool calls come back as `isError` results saying
so rather than dropping the connection.

## Remote client (HTTP)

Mint a token on the machine running `crowd` — minting is local-only, so this cannot
be done from a remote browser or over `/rpc`:

```bash
crow mcp token mint --name grok-bot --scope board:read
# or, for a client that may also capture Scratch items:
crow mcp token mint --name capture-bot --scope todos:read --scope todos:write
```

```json
{
  "saved": true,
  "token": "crow_mcp_kJ8x…",
  "warning": "This token is shown once and cannot be recovered.",
  "record": { "id": "…", "name": "grok-bot", "prefix": "kJ8x…", "expires_at": "…" }
}
```

Copy it now. Only a SHA-256 hash is stored, so there is no `--reveal` to come back
to; a lost token is replaced, not recovered.

Then point the client at the endpoint. `crow mcp connect` prints this snippet with
your URL in it, and Settings → Web access fills in the token right after **Mint
token**:

```json
{
  "mcpServers": {
    "crow": {
      "url": "https://crow.example.ts.net/mcp",
      "headers": { "Authorization": "Bearer crow_mcp_kJ8x…" }
    }
  }
}
```

Or by hand:

```bash
curl -s https://crow.example.ts.net/mcp \
  -H 'Authorization: Bearer crow_mcp_kJ8x…' \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
```

**Expose it the same way you expose the web UI**: bind `crowd` to loopback and put
an HTTPS proxy (Tailscale serve, ngrok) in front. `/mcp` does not require the web
password — a bearer token replaces it — but it does not create a way in that the
proxy has not already permitted.

Tokens are listed and revoked from either side:

```bash
crow mcp token list
crow mcp token revoke --name grok-bot
```

Settings → Web access has the same controls, local browser only.

## Send work to another machine

If you run Crow on two machines, an agent on one can start work on the other over
MCP: the Manager on your laptop (the **source**) calls the spawn tools of the Crow on
your desktop (the **target**). Nothing sits between the two but your tailnet. This is
the direct path, with no queue. [Direct or queued](#direct-or-queued) says when to use
the host picker or `crow dispatch` instead.

In the commands below, replace `<target>.<tailnet>.ts.net` with the target's MagicDNS
name and `{devRoot}` with the source's development root.

### 1. On the target

Do these in order. The password comes first because `crowd` refuses remote requests to
the web UI until one is set, and the check in step 2 would show "Remote access is off"
instead of a login.

1. **Set a web password.** `/mcp` never asks for it, since the token replaces it there.

   ```bash
   crow web-password set
   ```

2. **Turn on [Tailscale](tailnet.md#open-crow-on-your-tailnet)**, and leave `crowd` on its
   loopback bind (the default, `127.0.0.1:8787`). Only your tailnet can reach the address.

   ```bash
   crow tailscale on           # "state": "ok", and the address as "url"
   ```

   Then open that address on the source. It should ask for the web password. When it has
   a port, such as `:8443`, keep it in every command below.
3. **Check that `crow mcp connect` prints that address** as `base`. If it prints another
   one, set it:

   ```bash
   crow mcp public-url set https://<target>.<tailnet>.ts.net
   ```

4. **Check that its workspaces track the repos you will send**, under Settings →
   Workspaces. The URL tools open only [what the target's own workspaces
   track](#urls). What the source tracks doesn't count.
5. **Keep it awake.** Turn off automatic sleep in its energy settings, and leave
   `crowd` running.
6. **Mint a token for the source**, named after it. The name is what the target's
   sessions and log show as the caller (`[via MCP: <name> <id>]`).

   ```bash
   crow mcp token mint --name <source-machine> --scope sessions:spawn --scope sessions:read
   ```

   The token is printed once. `sessions:spawn` starts agents with your permissions on
   the target, so a token carrying it always expires: in 90 days, or sooner with
   `--expires-in 30d`. Move it to the source through a password manager, not a chat or a
   ticket.

### 2. On the source

Pick the one Manager that will send work, and register the target in **that Manager's own
folder**. Claude Code loads a server added this way only in the folder it was added in,
and each Manager has a different one:

| Manager | Its folder |
| --- | --- |
| An extra Manager | `{devRoot}/.crow/managers/<session-id>` |
| The primary Manager | `{devRoot}` |

Either works. To make an extra one, which prints its `session_id`:

```bash
crow create-manager --workspace <workspace> --name "send to <target>" \
  --prompt "You will send work to the Crow on <target>. Reply ready, and wait."
```

On the target, this prints the line to register it with:

```bash
crow mcp connect | jq -r '.cases[] | select(.id=="remote_token") | .claude_add'
```

Change two things in it: name the server after the target (`crow` is the name the
source's own Crow goes by), and read the token from a variable. Run it in your own
terminal, not through an agent, so that the token stays out of the transcript as well as
the shell history:

```bash
cd {devRoot}/.crow/managers/<session-id>      # or {devRoot}, for the primary
read -rs TARGET_CROW_MCP_TOKEN      # paste the token, press Enter; nothing is shown
claude mcp add --transport http crow-<target> https://<target>.<tailnet>.ts.net/mcp \
  --header "Authorization: Bearer $TARGET_CROW_MCP_TOKEN"
```

Check it before you clear the variable:

```bash
curl -s https://<target>.<tailnet>.ts.net/mcp \
  -H "Authorization: Bearer $TARGET_CROW_MCP_TOKEN" \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | jq -r '.result.tools[].name'
# → create_manager, start_work, start_review, list_sessions, …
unset TARGET_CROW_MCP_TOKEN
claude mcp list                     # from the same folder: crow-<target> should be connected
```

Then restart that Manager's agent, because a running agent doesn't see a new server. Wait
until it is idle: for a new one, until it has answered "ready". The conversation carries
over.

```bash
# the primary
crow restart-manager

# an extra Manager on the SDK runtime ("agent_runtime": "sdk" in crow get-session)
crow set-runtime --session <session-id> terminal &&
  crow wait --session <session-id> --until idle --timeout 120 &&
  crow set-runtime --session <session-id> sdk

# an extra Manager in a terminal
crow recreate-terminal --session <session-id> \
  --terminal "$(crow get-session --session <session-id> | jq -r .agent_terminal_id)"
```

The `crow wait` matters: the switch back to `sdk` is refused while the terminal agent is
still starting. If a step fails, the Manager stays on the runtime it had reached, and you
can run the rest again.

Ask it to call `list_sessions` on `crow-<target>`. It should name the target's sessions,
not the source's.

- **Who gets it.** Only the Manager whose folder you registered it in. Another Manager,
  a new one included, needs the same steps in its own folder. `--scope user` would reach
  every Manager at once, but also every work session and review on the source, and any of
  them could then start agents on the target. Don't use it for this token.
- **If `{devRoot}` is itself a git repository**, Claude Code files the server under the
  repository's root whichever of these folders you add it from, so the primary and every
  extra Manager share it. Crow doesn't make the root a repository.
- **Where the token is.** Claude Code keeps it as plain text in `~/.claude.json`. Don't
  print that file in a session.
- **Another agent** (Codex, Cursor) needs the server in its own MCP configuration, with
  the same URL and header. Crow doesn't copy this one across.

### 3. Send work

Ask that Manager in plain words, and name the server: "on `crow-<target>`,
start work on https://github.com/acme/widgets/issues/42".

| To send | Tool | Example arguments |
| --- | --- | --- |
| A question or task with no ticket | [`create_manager`](#create_manager) | `{"prompt": "Find out why the nightly build is slow and report", "workspace": "Acme", "name": "slow nightly build"}` |
| A ticket | [`start_work`](#start_work) | `{"url": "https://github.com/acme/widgets/issues/42"}` |
| A pull request to review | [`start_review`](#start_review) | `{"url": "https://github.com/acme/widgets/pull/43"}` |
| One pull request's worth of work with no ticket | [`spawn_child`](#spawn_child) | `{"workspace": "Acme", "repo": "acme/widgets", "task": "Make the upload test deterministic"}` |

- `workspace` is a workspace on the target. `create_manager` falls back to the target's
  `defaults.managerWorkspace`, and fails if that isn't set either. `spawn_child` needs it
  named here, since a session on another machine can't be the parent.
- `start_work` is set up by the target's `crowd`, with no Manager. The call returns before
  the session exists.
- `start_review` refuses a pull request written by the `gh` account the **target** is
  signed in to, unless a workspace there lists the repo for
  [self-review](automation.md#reviewing-your-own-prs).
- `spawn_child` needs two things on the target: the SDK runtime for work sessions
  (`crow agents set --sdk-runtime true --work-runtime sdk`), and a clone of the repo in
  the workspace's folder.

Follow up with `list_sessions` for what is running, `get_session` for one session's pull
request and checks, and `list_stuck_sessions` for what is waiting on you. This token
can't answer a session that waits on a question or an approval. Do that in the target's
web UI, at `https://<target>.<tailnet>.ts.net`.

### 4. Limits

- **No queue.** If the target is asleep, offline or not running `crowd`, the call fails,
  or the tools aren't there at all because the server never connected. Nothing sends it
  again later. Once the target is back:
  1. Get the tools back, if the Manager has lost them. Claude Code retries the connection
     by itself for a while, then gives up. After that, restart the Manager with its command
     in [step 2](#2-on-the-source), which works for every kind. In a terminal Manager you
     can reconnect the server from `/mcp` instead; an SDK Manager has no such panel.
  2. Send the work again.
- **A lost answer isn't a refusal.** If a call timed out, or the connection dropped while
  it ran, the target may have started the session. Check `list_sessions` before you send
  it again.
- **3 starts an hour per token**, across all the spawn tools together. Refused calls
  count too. See [the guards](#the-guards-1).
- **Each machine uses its own accounts.** The target's sessions run on the agent
  subscription and the `gh` or `glab` login set up there. They spend that account's
  usage, and its pull requests and reviews carry that name.
- **You pick the machine.** Nothing here compares load.

#### Direct or queued

[Dispatch](dispatch.md) also sends sessions to your other machines, through a queue in
Corveil. The host picker uses it whenever you pick another machine. The picker is the
**Host** select in [New](automation.md#new-one-box-that-starts-anything), and `--host` on
`crow create-manager` and `crow spawn-child`. `crow spawn-child --host` is the queued
counterpart of `spawn_child` above.

| | Direct, over MCP (this section) | Queued: host picker, `crow dispatch` |
| --- | --- | --- |
| Needs | A tailnet or another HTTPS proxy, and a token | The workspace on both machines, with a Corveil gateway and session-log upload on, the `machines.identity` and `machines.dispatch` trials, and the target opted in with `crow machine dispatch enable`. The picker also needs `machines.picker`. |
| Who can send | Any MCP client that can set a header, through the target Crow's own MCP server | The picker and `crow dispatch` on the source, an MCP client signed in to **Corveil** as you, or a Corveil decision. Crow's own MCP server has no tool that queues a run. |
| Asks you first | No | Not for runs sent as you, that MCP client's included, unless the target opted in with `--require-approval`. A Corveil decision's run always [waits in the target's Inbox](dispatch.md#approval). |
| Target asleep | The call fails | A run sent with `crow dispatch --host <machine>` waits in the queue until the target takes it or it expires. The picker won't offer a machine that is offline. |
| Which machine | The one whose server you call | One you name, or the least loaded with `auto` |
| Follow up | `list_sessions`, `get_session`, `list_stuck_sessions` | `crow dispatch-status <run id>` |
| Limit | 3 starts an hour per token | 6 an hour by default, set on the target with `--per-hour` |

Use the queue when both machines are on Corveil and the work can wait, or when you want
Crow to choose the machine. Go direct when you don't use Corveil, when the agent that sends
the work should also follow the target's sessions with the same tools, or when you want to
know at once that it didn't start.

### 5. Revoke

On the target:

```bash
crow mcp token revoke --name <source-machine>
```

The next call with that token gets a `401`. Sessions it already started keep running.
Then remove the server on the source, in the folder you registered it in:

```bash
cd {devRoot}/.crow/managers/<session-id>      # or {devRoot}, for the primary
claude mcp remove crow-<target>
```

To take the target off your tailnet's HTTPS as well, run `crow tailscale off` there.

## Claude connectors (Desktop, mobile, web)

Claude's custom connectors run in Anthropic's cloud, not on your machine, and they
can't send a fixed `Authorization` header. They authenticate with OAuth, as the MCP
authorization spec describes, so Crow acts as its own OAuth authorization server for
`/mcp`. A connector added on claude.ai also works in Claude Desktop and the mobile
apps.

What happens when you add the connector:

1. Claude calls `/mcp`, gets a `401` whose `WWW-Authenticate` carries
   `resource_metadata="https://<host>/.well-known/oauth-protected-resource/mcp"`, and
   reads that document and `/.well-known/oauth-authorization-server`.
2. It registers itself at `/oauth/register` (RFC 7591 dynamic client registration,
   as a public client).
3. It opens `/oauth/authorize` in your browser. Crow shows a consent page with the
   app's name, the host it will send you back to (`claude.ai`), and a checkbox per
   scope. The read scopes the app asked for are ticked, except `transcripts:read`,
   which is listed with them but never ticked for you; `todos:write`,
   `sessions:prompt`, `sessions:status`, `sessions:spawn` and `sessions:merge` sit under
   **Allow it to change** and are never ticked for you either, even when the app asks for them.
   **You approve with Crow's web password.**
4. Claude exchanges the code (PKCE `S256` is mandatory) at `/oauth/token` and gets a
   one-hour access token and a refresh token, which rotates every time it is used.

### Set a web password first

Once these endpoints are public, the consent page is the only thing between a
stranger and a token. It does not rely on the web UI's own gate, which trusts
requests from the machine itself: it **always** asks for the web password, from
localhost too. If no web password is set, it says "Set a web password first" and
issues nothing.

```bash
crow web-password set
```

Or Settings → Web access, from a local browser.

### Expose only the MCP paths

Anthropic's servers must reach `/mcp`, so a tailnet-only `tailscale serve` is not
enough. Use Tailscale Funnel, but put it on its own port so the web UI stays
tailnet-only. Funnel is switched on per port, not per path, so funneling the port
your web UI uses would make the whole UI public.

Keep `crowd` bound to loopback (the default, `127.0.0.1:8787`), then publish only
these paths on port `8443`. Each one is mounted on its own: a `--set-path` mount
point without a trailing slash matches that exact path only, like Go's `ServeMux`,
so mounting `/oauth` alone would not reach `/oauth/token`. Exact mounts also keep
anything else under those prefixes off the Funnel.

```bash
for path in /mcp \
    /.well-known/oauth-protected-resource \
    /.well-known/oauth-protected-resource/mcp \
    /.well-known/oauth-authorization-server \
    /oauth/register /oauth/authorize /oauth/token; do
  tailscale funnel --bg --https=8443 --set-path="$path" "http://127.0.0.1:8787$path"
done
tailscale funnel status
```

Then check that only those paths are public. From a machine **off** your tailnet:

```bash
curl -s https://<machine>.<tailnet>.ts.net:8443/.well-known/oauth-protected-resource/mcp | jq .
# → "resource": "https://<machine>.<tailnet>.ts.net:8443/mcp"

curl -s https://<machine>.<tailnet>.ts.net:8443/.well-known/oauth-authorization-server | jq .token_endpoint
# → "https://<machine>.<tailnet>.ts.net:8443/oauth/token"

curl -s -X POST https://<machine>.<tailnet>.ts.net:8443/oauth/token | jq .error
# → "invalid_client" — the token endpoint is reachable (a 404 means a mount is missing)

curl -s -o /dev/null -w '%{http_code}\n' https://<machine>.<tailnet>.ts.net:8443/
# → 404 — the web UI is not on the Funnel port
```

Any tunnel that forwards exactly those paths, with their query strings, over HTTPS and sets
`X-Forwarded-For`, `X-Forwarded-Proto` and `X-Forwarded-Host` (cloudflared and ngrok
can) works the same way. Crow derives every URL in the metadata from those headers,
and trusts them only from a loopback peer.

The OAuth endpoints refuse a request that reached `crowd` directly from another
machine, or through a proxy that forwarded plain HTTP: the web password and refresh
tokens must not cross the network in clear.

### Add the connector

In claude.ai, open **Settings → Connectors → Add custom connector**. Enter a name and
the URL `https://<machine>.<tailnet>.ts.net:8443/mcp`. Leave the OAuth client ID and
secret empty; Claude registers itself. Click **Connect**, then approve on Crow's
consent page with the web password and the scopes you want.

Ask Claude on your phone "what's stuck in Crow?" and it calls `list_stuck_sessions`;
"which Crow decision pages are waiting on me?" calls `list_pages`.
If you ticked `todos:write`, "add 'retry flaky upload' to Crow Scratch" calls
`add_todo`. If you ticked `transcripts:read`, "what is crow-1559 doing?" calls
`get_session_activity`. With `sessions:prompt` as well, "answer crow-1559's question
with option 1" calls `get_session_activity` and then `answer_question`, and "tell
crow-1559 to run the tests and report" calls `send_prompt`. With `sessions:status`,
"pause crow-1559" calls `set_session_status`, and "I fixed the conflicts on
crow-1559, try the merge again" calls `retry_auto_merge`. With `sessions:merge`, "ship
crow-1559 when it's ready" calls `set_merge_setting`. With `sessions:spawn`, "start a Crow Manager to look into the flaky upload test" calls `create_manager`,
"start work on corveil/crow#1600" calls `start_work`, and "review corveil/crow#1601"
calls `start_review`.

### What a connected app holds

| | Lifetime | Stored by Crow as |
| --- | --- | --- |
| Access token | 1 hour | an ordinary `mcpTokens` record (SHA-256 hash), linked to its grant |
| Refresh token | 30 days, renewed on every use | a SHA-256 hash on the grant; each use replaces it |
| Authorization code | 5 minutes, single use | a SHA-256 hash, in memory only |

The scopes you tick at consent are the most the app can ever have. `tools/list` is
filtered by them exactly as for a minted token, and a refresh can narrow them but
never widen them. A code used twice revokes the grant it produced, because a second
use means someone else has the code.

Connected apps appear in `crow mcp token list` under `grants`, and in Settings → Web
access under **Connected apps**. Revoking one kills its refresh token and every
access token it holds:

```bash
crow mcp token revoke --name Claude
```

Fresh registrations are kept in memory until you approve one, so an
unauthenticated caller can't grow `config.json`. If `crowd` restarts between Claude
registering and you approving, start the connection again.

Crow advertises dynamic registration only. It does not accept Client ID Metadata
Documents, because that would mean fetching an arbitrary URL on an unauthenticated
request. Claude falls back to dynamic registration when CIMD is not advertised.

## Protocol support

Crow is **dual-era**: it answers both the current stateless revision and the older
handshake, on one endpoint, deciding per request.

| Revision | How a request identifies itself | Supported |
| --- | --- | --- |
| `2026-07-28` | `_meta["io.modelcontextprotocol/protocolVersion"]` + `MCP-Protocol-Version` header | yes — including the mandatory `server/discover` |
| `2025-11-25`, `2025-06-18`, `2025-03-26` | an `initialize` handshake | yes |

That matters because `2026-07-28` removed the `initialize` handshake, protocol-level
sessions, and the GET stream only recently, and most shipping clients still open with
the handshake. A client needs to know nothing about this.

HTTP specifics, for anyone debugging with `curl`:

| Situation | Response |
| --- | --- |
| No or bad token | `401` + `WWW-Authenticate: Bearer realm="crow-mcp", resource_metadata="…"` (`error="invalid_token"` when a token was presented) |
| Invalid `Origin` | `403` |
| `GET` / `DELETE /mcp` | `405` — this revision has no GET stream or sessions |
| Unknown method | `404` + JSON-RPC `-32601` |
| Unsupported protocol version | `400` + `-32022`, carrying the `supported` list |
| Header disagrees with body | `400` + `-32020` |
| Notification (no `id`) | `202`, no body |

## See also

- [ADR 0019](adr/0019-read-only-mcp-server.md) — why the surface is task-shaped
  rather than one tool per RPC, how it relates to CROW-528, and the CROW-1491
  amendment that allows writes under named write scopes
- [ADR 0016](adr/0016-cli-control-plane-parity.md) — the ledger that gates which
  RPCs may be exported
- [cli-reference.md](cli-reference.md#mcp-commands) — the `crow mcp` verbs
