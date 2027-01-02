# `crow` CLI Reference

The `crow` CLI communicates over a Unix socket at `~/.local/share/crow/crow.sock` (override with `CROW_SOCKET`). A server must be listening on it for RPC commands to succeed — the `crowd` daemon owns this socket. When the socket is unreachable (Cursor sandbox), the CLI retries over loopback `POST /rpc` (`http://127.0.0.1:8787/rpc`; `CROW_HTTP_URL` / `CROW_HTTP_PORT`). An explicit `CROW_SOCKET` disables that fallback unless an HTTP override is also set. `crow setup` and `crow autostart` are the only subcommands that work with nothing listening.

All commands print JSON to stdout on success. Session and terminal identifiers are full UUIDs (e.g. `a1b2c3d4-e5f6-7890-abcd-ef1234567890`) — short names are not accepted.

Every subcommand source lives in `Packages/CrowCLI/Sources/CrowCLILib/Commands/`.

This page is the guide: what each verb is for, what it returns, and where it bites. For the exhaustive machine-generated surface — every subcommand and every flag, straight from the commands themselves — see [`cli.md`](cli.md). A test fails the build if a verb documented there is missing here (CROW-808).

---

## Setup

### `crow setup`

First-time setup wizard. Checks for runtime dependencies (`git`, `gh`, `claude`), prompts for a development root and workspaces, then writes `~/Library/Application Support/crow/devroot` and scaffolds `{devRoot}/.claude/`.

```bash
crow setup
crow setup --dev-root ~/Dev
```

| Flag         | Required | Description                                 |
| ------------ | -------- | ------------------------------------------- |
| `--dev-root` | no       | Skip the interactive dev-root prompt        |

This is one of two subcommands that do not require a running daemon (see `crow autostart`).

---

## Autostart

### `crow autostart install | uninstall | status`

Registers `crowd` to start at login. On macOS this is a launchd LaunchAgent at `~/Library/LaunchAgents/com.corveil.crowd.plist`, logging to `~/Library/Logs/crow/crowd.log`. On Linux it is a systemd `--user` unit at `~/.config/systemd/user/com.corveil.crowd.service`, logging to `$XDG_STATE_HOME/crow/crowd.log` (falling back to `~/.local/state/crow/crowd.log`). Runs locally instead of over the socket, so it works with the daemon down (which is the point). Other platforms report `supported: false` rather than pretending to register anything. The same control lives at Settings → General → Autostart for a local browser.

```bash
crow autostart install
crow autostart install --host 0.0.0.0 --port 8080 --dev-root ~/Dev
crow autostart status --json
crow autostart uninstall
```

Bare `crow autostart` is `status`. `install` is idempotent and re-points the login item at the current `crowd` on every run, so an upgrade never leaves a stale registration. When a `crowd` is already running, `install` writes the login item and leaves the live process alone — it takes effect at next login rather than spawning a duplicate the single-instance guard would refuse.

| Flag         | Applies to        | Description                                                              |
| ------------ | ----------------- | ------------------------------------------------------------------------ |
| `--binary`   | install, status   | Path to `crowd` (default: next to this `crow`, then `PATH`)              |
| `--host`     | install           | Bind host passed to `crowd`                                              |
| `--port`     | install           | HTTP port passed to `crowd`                                              |
| `--dev-root` | install           | Development root passed to `crowd`                                       |
| `--socket`   | install           | Unix socket path passed to `crowd`                                       |
| `--json`     | all               | Print the status object instead of the human summary                     |

The status object reports `enabled` (registered at login), `running` (a `crowd` is answering right now), `loaded` (launchd / systemd knows it in this session), and `stale` (the registration points at a different binary than `--binary` / the resolved one).

---

## Session Commands

### `crow new-session`

Create a new session.

```bash
crow new-session --name "feature-name"
crow new-session --name "crow-1149-explore-jwt" --explore
crow new-session --name "crow-1622-sdk-launch" --runtime sdk --agent claude-code
crow new-session --name "docs-typo-sweep" --autonomy ship
crow new-session --name "feature-name" --request-key "$(uuidgen)"
```

| Flag        | Required | Description                                                                 |
| ----------- | -------- | --------------------------------------------------------------------------- |
| `--name`    | yes      | Session name                                                                |
| `--kind`    | no       | `work` (default) or `manager`                                               |
| `--agent`   | no       | Agent kind; defaults to the configured default                              |
| `--explore` | no       | Stamp the session as exploration (read/explain only). Invalid with `--kind manager`. |
| `--cascade` | no       | Stamp the session as an epic's cascade session, which starts the sub-tickets' sessions and opens no PR. Invalid with `--kind manager` and `--explore`. `setup.sh --cascade` passes it |
| `--runtime` | no       | How the agent runs: `terminal` or `sdk`. Defaults to the configured runtime (see below). Any other value is rejected. |
| `--autonomy` | no      | Who merges the session's PR: `ship`, `ask` or `hold` (crow#1977, see [The merge setting](#the-merge-setting-crow-merge-gate-crow-set-autonomy-crow-mark-wip)). Without it the session starts with its default, Ask me unless its workspace says otherwise. The reply then also carries `autonomy` and `seed`, what the setting means for the agent, which crowd gives the agent itself once it is up. Invalid with `--kind manager`. |
| `--model`, `--effort`, `--permission-mode` | no | [How the session's agent runs](#the-agent-a-session-starts-with), on the SDK runtime only |
| `--request-key` | no   | A UUID you generate for this session, so the command can be repeated safely (see below). |

Returns `{"session_id": "<uuid>", "name": "...", "agent_kind": "...", "agent_runtime": "terminal"|"sdk"}`. The `isExplore` tag is what the board/sidebar "Exploring" badge reads. `setup.sh --explore` passes this flag.

**The runtime.** An explicit `--runtime` wins. Without one, a work session gets `sdk` only when the SDK runtime is on (`crow agents set --sdk-runtime true`), its work runtime is `sdk` (`--work-runtime sdk`), the session's agent is `claude-code`, `codex` (crow#1872), `opencode` (crow#2037), `grok` (crow#2042) or `antigravity` (crow#2044), and, for all but Claude Code, this host can start it on the SDK (its entry in `harnesses` in [`crow agents runtime-status`](#crow-agents-runtime-status): the runner starts it and the host's binary passes); otherwise `terminal`. So a configured default never fails a create, and never puts a Codex session on a runtime that can't start it (a Codex work session switches runtimes once its thread exists, crow#1874, but one whose runner never started has no thread to move): with another agent, or with Codex while the runner starts Claude Code only (until [crow#1870](https://github.com/corveil/crow/issues/1870)) or the host's `codex` is missing or too old, it falls back to `terminal`. A Claude Code session isn't held back by the host check: its start says what the host lacks. An explicit `--runtime sdk` is refused, and no session is created, when the SDK runtime is off ("The SDK runtime is off: crow agents set --sdk-runtime true"), when the agent is none of the five ("The SDK runtime runs Claude Code, Codex, OpenCode, Grok Build and Antigravity only"), for all but Claude Code when its `harnesses` entry is false, with the host check's reason ("The SDK runtime can't start codex here: This Crow's SDK runtime runner can't start codex (it runs claude). Create the session with --runtime terminal."), or for a Manager (`new-session` creates work sessions only; a Manager on the SDK comes from [`crow create-manager --runtime sdk`](#crow-create-manager)). Creating a session starts nothing: an SDK session's agent starts with [`crow start-agent`](#crow-start-agent), a terminal session's with a managed terminal (`setup.sh` does both, except that it starts Antigravity on the SDK runtime only).

**Repeating it safely** (crow#1935). When crowd doesn't answer (no connection, a timeout, or a connection closed before the reply), `new-session` exits `75`, and the session may or may not exist. Run it again with the same `--request-key`: a session already created with that key is returned as it is, whatever the other flags say, and otherwise one is created. Only the key is matched, never the name. The key is stored with the session, so this also holds after crowd restarts. A refusal from crowd never exits `75`. `setup.sh` generates a key for each run and does this once by itself, after waiting up to about a minute for crowd to answer `crow find-session --request-key`. A crowd from before the key ignores it, so against one that refuses that lookup `setup.sh` doesn't repeat the request; with a `crow` CLI from before it, `setup.sh` creates the session without a key and never repeats it.

**The parent** (crow#1820). Run inside a Crow session, `new-session` sends `$CROW_SESSION_ID` as `from_session`, and the new session records that session as its `parent_session_id` (see [Session lineage](#session-lineage)). `setup.sh` runs `new-session` with the `CROW_SESSION_ID` of the agent that ran `/crow-workspace`: its own shell's in the full flow, and the one `crow start-work` passes to the `setup.sh` crowd runs on the fast path. So a work session a Manager sets up records that Manager.

### `crow rename-session`

```bash
crow rename-session --session <uuid> "new-name"
```

| Arg / Flag  | Required | Description     |
| ----------- | -------- | --------------- |
| `--session` | yes      | Session UUID    |
| *(positional)* `NAME` | yes | New name |

### `crow select-session`

Make the given session the active session in the web UI.

```bash
crow select-session --session <uuid>
```

### `crow mark-session-visited`

Record that the operator opened a session, now. An SDK session's `unseen_completion` (see [`crow get-session`](#crow-get-session)) is true when its latest run completed after the last visit (or, never visited, after the session was created). The week after which an idle session [moves to Later](automation.md#snooze) counts from it too, for every kind of session. The web UI calls it when it opens a session, when a refresh finds the open one with an unseen completion or a Woke pill, and hourly while one stays open on screen. Prints `{"session_id": "...", "visited_at": "<ISO 8601>"}`.

```bash
crow mark-session-visited --session <uuid>
```

### `crow list-sessions`

Print all sessions. Each row includes `is_explore` (`true` when launched with Start Exploring / `crow:explore`), `is_cascade` (`true` for an [epic's cascade session](automation.md#cascading-an-epic)), `agent_runtime` (`terminal` or `sdk`), `agent_runner`, `agent_conversations`, `context`, `parent_session_id` and `notify_parent`, the same values `crow get-session` returns.

Each row also carries `inbox_at` (crow#1819): when the session last came back to you, as ISO 8601 with milliseconds. It is the latest of the session's creation, the last prompt it was sent (for an SDK session, the start of its current run), the end of its latest run and the opening of the request it waits on. The web sidebar sorts by it.

`state` and `needs_you` (crow#1987) say where the sidebar shows the session and why. `state` is `needs_you`, `working` (every other open session, idle ones included), `later` (snoozed) or `done`. `needs_you` lists what waits on you, most urgent first, as `{kind, message, since}`; it is empty when nothing does. A snoozed session keeps its list. [The sidebar's four sections](automation.md#the-sidebars-four-sections) lists the kinds. `status` is separate: it is what `crow set-status` stores.

```bash
crow list-sessions | jq -r '.sessions[] | select(.state == "needs_you") | [.name, .needs_you[0].message] | @tsv'
```

Beside `sessions`, `flags` maps each global [trial flag](trial-flags.md) to whether it is on, so the web UI follows `crow flag on|off` within one poll.

A parent's row carries `children` (crow#1830), oldest first: one entry per session whose `parent_session_id` is that row's `id` (the primary Manager excepted), with its `id`, `name`, `kind`, `status`, `pill` and `pr`. `pill` is the kind of status pill the child's own row draws, in the web's order: `approval`, `question`, `working`, `exited`, `usage_limit`, `failed`, `waiting_children` (Waiting on N: its own run ended while children of its own, other than Managers, are live), `completed`, or null. Any open child can draw one. `pr` is null with no PR link, else its `label` and `url` and, once Crow has read the PR, the state its badge draws: `state` (`open`, `merged` or `closed`), `checks`, `review`, `merge`, `ready_to_merge`, `has_blockers` and `failed_checks` (`state` is null until then). A session with no children has no `children` key. See [Child sessions](automation.md#child-sessions).

The web sidebar [nests](automation.md#nested-sessions) a session under its `parent_session_id`. `family_parent_id` (crow#2032) is where the nesting goes on once that parent is deleted: the nearest session above it that still exists. It is `null` while the parent exists and when nothing above it does, and it is for display only. Beside `sessions`, `failing_jobs` lists the [jobs that keep failing](#job-commands), and `merge_alerts` the repos [whose merges cost more than usual](merge-numbers.md#when-a-number-jumps), and `aws_waits` the AWS profiles [a session waits on](automation.md#aws-sign-ins), for the web Inbox.

```bash
crow list-sessions
crow list-sessions | jq '.sessions | sort_by(.inbox_at) | reverse | .[].name'   # newest first
crow list-sessions | jq '[.sessions[] | select(.children) | {name, children: [.children[] | {name, status, pill, pr: .pr.label}]}]'
crow list-sessions | jq '.flags["ci.fullChip"]'
```

### `crow get-session`

```bash
crow get-session --session <uuid>
```

Returns full session details: id, name, status, `kind` (`work`, `review`, `job` or `manager`), agent, `agent_runtime` (`terminal`, or `sdk` for a session that runs on the Agent SDK), `agent_runner` (an SDK session's detached runner: `{state, pid, runner_id, connected, protocol, versions, turn_state, pending_requests, live_tasks, usage_limit}`, where `live_tasks` holds the ids of the tasks its runner runs that aren't housekeeping (a background command, Monitor or subagent, which stopping the runner ends), where `usage_limit` is `{since, resets_at, source, message}` while the usage limit the runner last reported lasts (until `resets_at`, a completed turn or a rate-limit update with nothing rejected) and null otherwise, and `state` is `stopped`, `starting`, `running`, `reconnecting`, `stopping` or `replacing`; null for a terminal session), ticket metadata, timestamps, lock state, org-goal/alignment fields, and `is_explore` (true when launched with Start Exploring / `crow:explore`). (Worktrees, terminals and links have their own verbs — `crow list-worktrees`, `crow list-terminals`, `crow list-links`.)

It also reports whether the agent can take input (CROW-1475). `crow list-sessions` carries the same fields on every row.

| Field               | Meaning |
| ------------------- | ------- |
| `agent_state`       | `starting`, `idle`, `working`, `waiting_permission`, `usage_limited` or `exited`; `null` when a terminal session has no agent terminal. Always set for an SDK session |
| `last_prompt_at`    | When the agent last reported a submitted prompt (`UserPromptSubmit` hook), ISO 8601 with milliseconds; `null` until one arrives after `crowd` starts, and always `null` for a harness that sends no prompt-submit hook (Antigravity) |
| `agent_terminal_id` | The agent's terminal — the one to `crow send` to; `null` when there is none, and always `null` for an SDK session, whose agent runs in a detached runner |
| `usage_limit`       | `{since, resets_at, source, message}` while the agent is stopped at its account's usage limit (CROW-1541), else `null`. `resets_at` is `null` when Crow couldn't read a reset time; `source` is `transcript` or `pane`, or `runtime` for an SDK session |

`agent_state` combines signals Crow already has. `starting` means the agent was launched but hasn't sent a hook yet, or sent its first one less than 1.5s ago (a composer can still be drawing). A work terminal whose launch hasn't been typed yet is also `starting`. A harness that sends no startup hook (Antigravity, and OpenCode before its first prompt) leaves `starting` 10s after launch once its process owns the pane. `idle`, `working` and `waiting_permission` follow the hook-driven activity (the sidebar dot). `exited` means the agent pane is back at a shell, the primary Manager's exit monitor fired, a work session's relaunch brought no agent up within 60s, or the terminal never came up. `usage_limited` means the agent stopped at its account's usage limit (Codex today, read from its rollout): text sent now is lost, so wait for `usage_limit.resets_at`. Crow holds its own auto-respond prompts until then. Wait on it with [`crow wait`](#crow-wait), or use `crow send --wait-ready`.

An SDK session (`agent_runtime: sdk`) has no pane and its hooks don't move its state: `agent_state`, `activity` and `attention` come from its runtime events and its runner (#1621). `exited` means no runner serves it (it stopped, never started, or fell back to the terminal); a session whose idle runner Crow parked ([Parked sessions](agent-runtime.md#parked-sessions), crow#1818) reads `idle` instead, since its next input starts a runner. `starting` means the runner was spawned and hasn't connected yet. Right after `crowd` starts, until it has reattached the runners and loaded the event store, every SDK session also reads `starting`: its state isn't known yet, and Crow's PR automation waits for it rather than treating the agent as gone. A pending approval of any kind is `waiting_permission` with `attention` `permission_prompt`; a pending question is `waiting_permission` with `attention` `question`. `usage_limited` means the latest run failed at the usage limit and the reset time is still ahead. A run in progress is `working`. A session whose run ended while a background command, subagent or workflow it started still runs (`background_tasks`, #1696) reads `activity: working`, with `doing_now` naming that work, and flags no `unseen_completion` until the last one ends. Its `agent_state` is `idle`: the agent is at its prompt, and a message starts a run beside that work, so `crow send --wait-ready` and `crow wait --until idle` don't wait on a command that may never end, such as a dev server. A Monitor never holds it, though it is listed. After a run ends, the session still reads `working` for 2 s, so a queued or steered next run never blinks it to `done`. After the last background task ends with no run active it holds 5 s, for the run Claude Code wakes the agent with to read it; `agent_state` stays `idle` through that hold. A pending request, `exited`, `usage_limited` and a failed run show at once. Then a completed run is `activity: done`, a failed one `activity: waiting`, and an interrupted or cancelled one `activity: idle`, all with `agent_state: idle`.

SDK sessions also carry these fields. Terminal sessions never have them.

| Field                     | Meaning |
| ------------------------- | ------- |
| `pending_request`         | What the agent waits on: `{id, kind, tool_name, since, response_capability}`, or `null`. An MCP server's form (`mcp_elicitation` with fields) adds `item_id`, `reason` and `questions` (`{id, header, question, multi_select, options, default, required}`): `crow approve --answer` names a field by its `id`. With several open, approvals come before questions and newer before older. `kind` is `command`, `file_read`, `file_change`, `mcp_elicitation`, `permission` or `user_input` (a question); `response_capability` is `live`, or `message` for a request answered by sending a message, which doesn't block the turn |
| `doing_now`               | A short line about what the agent is doing (`Running swift`, `Editing Session.swift`, `Reading README.md`, `Searching`, `Fetching example.com`, `corveil: search`, `Running 2 subagents`, `Thinking`, `Writing`, `Waiting for approval: Bash`, `Waiting for your answer`), at most 120 characters. A command shows only its program's name, never its arguments. `null` unless the session is working or waiting on a request |
| `running_subagents`       | How many subagents are running, whether or not the turn that launched them is still open |
| `background_tasks`        | The live tasks that aren't housekeeping, oldest first, whether or not a run is active (#1696): `[{task_id, kind, description, started_at, parent_task_id}]`. `kind` is `shell` (a background command), `monitor`, `subagent`, `workflow` or `other`; `description` is never a full command line (a command with no description of its own is named by its program). Empty when nothing runs |
| `last_error_class`        | The latest run's failure class (`usage_limit`, `provider_error`, `transport_error`, `permission_error`, `validation_error`, `unknown`), or `null` once a run completes |
| `working_since`           | ISO 8601: when the current working stretch began; `null` when no run is active and no background work keeps the session working |
| `latest_run_completed_at` | ISO 8601: when the latest run ended, or `null` |
| `unseen_completion`       | `true` when the latest run completed (not interrupted or cancelled) after the operator last opened the session ([`crow mark-session-visited`](#crow-mark-session-visited)), or after the session was created when it was never opened, so a session started in the background flags its first finished run |

An SDK session's `attention` is how often it needed the operator (crow#1812). It is `null` for a terminal session, whose inputs Crow can't count. Don't confuse it with the `attention` string on `list-sessions` rows, which names a pending notification.

```json
{"measured": true, "kickoff_at": "2026-12-14T09:00:00Z", "touches": 3,
 "by_kind": {"message": 2, "answer": 1, "approval": 0, "stop": 0, "quick_action": 0},
 "messages": {"start": 1, "steer": 1, "queue": 0}, "via_mcp": 1, "session": 4,
 "first_touch_at": "2026-12-14T09:40:00Z", "last_touch_at": "2026-12-14T11:05:00Z",
 "asks": {"opened": 2, "resolved": 1, "open": 1, "wait_total_s": 412.5, "wait_longest_s": 300, "open_wait_s": 300}}
```

| Field | Meaning |
| ----- | ------- |
| `measured` | `true` once Crow saw the session's kickoff (its first message). A session started before crow#1812 never is, and the Scorecard leaves it out |
| `kickoff_at` | When the kickoff went in. The kickoff is never a touch, whoever sent it |
| `touches` | Inputs from the operator after the kickoff: the web, `crow send` and `crow quick-action` outside a Crow session, and MCP |
| `by_kind` | Touches by kind. `message` is a message (`messages` splits it into `start`, a new turn; `steer`, into a running turn; and `queue`, sent from the queue), `answer` a question's answer, `approval` an approval's decision (an MCP server's form filled in and approved too), `stop` a Stop or a task stop, `quick_action` a PR quick action |
| `via_mcp` | How many of the touches came in over MCP; they are in `touches` too |
| `session` | Inputs from another Crow session (a Manager's `crow send`): not touches |
| `asks` | The "needs you" asks (approvals and questions). `wait_total_s` and `wait_longest_s` count each resolved ask's wait, and an open ask's wait so far (`open_wait_s`) |

Crow's own inputs (auto-respond, held prompts, merge notices, jobs, Scratch) aren't counted. The record is copied into a durable snapshot when the session completes or is archived, when a PR of its merges, and before it is deleted, with or without telemetry, for the Scorecard's Attention card ([`crow get-scorecard`](#crow-get-scorecard)).

It also reports which gateway the session launches with, so a rejected credential can be traced without starting a session:

| Field              | Meaning                                                                       |
| ------------------ | ----------------------------------------------------------------------------- |
| `workspace_id`     | The workspace claiming this session, or `null`                                 |
| `workspace_name`   | Its name, or `null`                                                            |
| `workspace_match`  | How it was claimed: `worktree_path`, `repo_slug`, `manager`, or `workspace` (a tagged Manager) |
| `gateway_set`      | Whether that workspace has a gateway configured                                |
| `gateway_base_url` | The gateway's base URL, or `null`                                              |

These are the **redacted** subset — a set flag and the non-secret base URL, never header names or values, because `get-session` is readable by a remote `/rpc` client. Headers live in `crow gateway get`, which is local-only.

`workspace_match` distinguishes the two lookups: work and job sessions match by worktree path, while review clones (which live under `crow-reviews/`) match by the PR's `owner/repo`. Those can land on **different workspaces for the same repo**, so a work session and a review of that repo's PR may use different gateways — see [configuration.md](configuration.md#which-gateway-applies). A `null` `workspace_name` with `gateway_set: false` means nothing claimed the session at all; a non-null name with `gateway_set: false` means the workspace claimed it and has no gateway.

`agent_conversations` lists every conversation the session's agent has run, oldest first (CROW-1476): `[{"id":"…","agent_kind":"claude-code","started_at":"…","last_active_at":"…"}]`. `id` is the agent's own conversation id: a Claude Code session id (the transcript's file name), a Codex thread id, a Cursor chat id. It is the id a gateway's request log records from the request body. `started_at` and `last_active_at` are when Crow first and most recently saw a hook carrying it, to the minute; both are `null` for a conversation recorded before Crow stamped them. A `/clear`, a resume and an agent handoff each add a row. Work sessions recorded only their latest conversation before CROW-1476, so an older work session lists at most one.

`context` is how much context the agent carries and whether its prompt cache has likely expired (CROW-1493), read from the latest model call in its transcript: `{"tokens":512004,"max_tokens":1000000,"model":"claude-opus-5-5","last_request_at":"…","idle_seconds":4210,"cache_ttl_seconds":3600,"cache_expired":true,"large":true,"compacted_at":null}`. `cache_expired: true` means the next message will likely re-write the whole context at the cache-write price. `large` compares `tokens` with `contextCompaction.minContextTokens`. It is `null` for a harness other than Claude Code or Codex, and until the agent's first hook reports its conversation id. Every field is described in [Context size and compaction](context-compaction.md).

`parent_session_id` is the session that spawned this one, or `null` (crow#1820). See [Session lineage](#session-lineage). `notify_parent` is `true` or `false` for a child [`crow spawn-child`](#crow-spawn-child) started (whether its parent gets [child notices](automation.md#child-notices) from it), and `null` for every other session (crow#1831).

#### Session lineage

crowd records which session spawned each new session, once, when it is created. The parent is the session whose agent made the spawn call:

| Spawned by | Parent |
| --- | --- |
| `crow new-session` (so `setup.sh`, and `/crow-workspace` and every skill built on it), `crow create-manager`, `crow start-review`, `crow start-work`, `crow todo explore`, `crow todo ticket` | The session in `$CROW_SESSION_ID`, which each sends as `from_session` |
| MCP `create_manager`, `start_review`, `explore_todo`, `ticket_todo` over `crow mcp serve` | The session `crow mcp serve` runs in (its own `$CROW_SESSION_ID`, never a tool argument) |
| [`crow spawn-child`](#crow-spawn-child) and MCP `spawn_child` | `--parent` / `parent_session_id`, else the session in `$CROW_SESSION_ID` (`spawn-child`) or the one `crow mcp serve` runs in (`spawn_child`). |
| MCP over a token or an OAuth grant | None: the caller isn't a Crow session |
| MCP `start_work`, `crow work-on-issue`, the web UI (New, the board), auto-review, scheduled jobs, label watchers | None |

`from_session` becomes the parent only when it names a session that exists at that moment. A missing, stale or unknown value records none and never fails the spawn. The field is never changed afterwards: deleting the parent leaves its children's `parent_session_id` as it was, and readers treat a parent that no longer exists as none. (The sidebar goes on from `family_parent_id`, on [`crow list-sessions`](#crow-list-sessions) rows.) Sessions created before Crow recorded this (crow#1820) have none. Over MCP the caller's session is used only as the parent: `create_manager` still refuses `from_session` and never takes a workspace from the caller. Log sync sends the parent with each upload (see [session-log-collector.md](session-log-collector.md)).

```bash
crow get-session --session <child-uuid> | jq .parent_session_id
crow list-sessions | jq -r '.sessions[] | select(.parent_session_id != null) | "\(.name) <- \(.parent_session_id)"'
```

### `crow find-session`

```bash
crow find-session --agent-session 0b1e2d3c-1111-4222-8333-444455556666
crow find-session --agent-session 0b1e2d3c
crow find-session --agent-session ~/.claude/projects/-Users-me-dev-repo/0b1e2d3c-1111-4222-8333-444455556666.jsonl
crow find-session --request-key 6f9619ff-8b86-4011-b42d-00c04fc964ff
```

The reverse of `agent_conversations`: from an agent's conversation id to the Crow session that ran it (CROW-1476). `--agent-session` takes the full id, a unique prefix of at least 4 characters (compared case-insensitively), or a transcript path, which is reduced to its file name without `.jsonl`. It returns:

```json
{"session_id":"…","name":"crow-1476-session-id-mapping","status":"active","kind":"work","agent_kind":"claude-code",
 "conversation":{"id":"0b1e2d3c-…","agent_kind":"claude-code","started_at":"…","last_active_at":"…"}}
```

An exact id wins over longer ids it prefixes. A prefix that matches more than one conversation fails and lists up to five of them; so does an id no session has run. `--request-key` instead takes the key a [`crow new-session`](#crow-new-session) was given (crow#1935) and prints `{"request_key", "session_id", "name"}`, the last two `null` when no session has it; it exits `75` when crowd doesn't answer. The gateway side of the `--agent-session` mapping is the `X-Crow-Session` header ([configuration.md](configuration.md#crow-session-header)).

### `crow set-status`

```bash
crow set-status --session <uuid> active
crow set-status --session <uuid> paused
crow set-status --session <uuid> inReview
crow set-status --session <uuid> completed
crow set-status --session <uuid> archived
crow set-status --session <uuid> archived --with-children
```

| Arg / Flag                | Required | Description                                             |
| ------------------------- | -------- | ------------------------------------------------------- |
| `--session`               | yes      | Session UUID                                            |
| *(positional)* `STATUS`   | yes      | `active`, `paused`, `inReview`, `completed`, `archived` |
| `--with-children`         | no       | With `archived`: archive the session's live children too |

`paused` is an older name for setting a session aside (crow#1987). It snoozes the session with no end time, as `crow snooze-session --indefinitely --wake-on review,checks,closed` does, keeps an open session's status, and prints the snooze fields too. Like any snooze you give no end time, it [holds the session](automation.md#snooze). `active` ends a snooze. `inReview` doesn't: it is about the PR.

Prints `{session_id, status}`. Completing a session also prints `live_children` (crow#1830): how many of its children are still live (not completed or archived). That counts every session that names it as parent, not only `spawn-child`'s. They keep running; auto-complete would have waited for them, except for Managers ([Child sessions](automation.md#child-sessions)).

```bash
crow set-status --session <uuid> completed | jq .live_children
```

Archiving a session that still has live children (sessions [`crow spawn-child`](#crow-spawn-child) started from it, not completed or archived; not a session that only records it as parent, nor a child spawned before child notices) archives the session alone and asks about them: the answer carries `live_children` and a `warning`, printed on stderr, that names them and gives the command that archives them too. `--with-children` is that command: it archives the session and each live child, and lists them under `children` (`session_id`, `name`, and `status`, or `error` for one that couldn't be archived). It goes with `archived` only. Archiving a child never touches its parent ([crow#1831](https://github.com/corveil/crow/issues/1831)).

```json
{"session_id": "…", "status": "archived", "live_children": 2, "warning": "Session api-work is archived, and its 2 children still run: api-retry-backoff (…), infra-terraform (…). Also archive its 2 children? Run: crow set-status --session … archived --with-children"}
{"session_id": "…", "status": "archived", "children": [{"session_id": "…", "name": "api-retry-backoff", "status": "archived"}, {"session_id": "…", "name": "infra-terraform", "status": "archived"}]}
```

### `crow set-locked`

Lock a session so the retention reaper leaves it alone. Cleanup deletes completed/archived sessions once they age past the `retention_hours` set under [Settings Commands](#settings-commands) — locking exempts a session from that, and unlocking returns it to the pool. Independent of status: a locked session still moves through `active` → `completed` normally, it just never gets swept.

```bash
crow set-locked --session <uuid> true
crow set-locked --session <uuid> false
crow set-pinned --session <uuid> true   # deprecated alias, still accepted
```

| Arg / Flag              | Required | Description                |
| ----------------------- | -------- | -------------------------- |
| `--session`             | yes      | Session UUID               |
| *(positional)* `LOCKED` | yes      | `true` or `false`          |

`crow set-pinned` is a deprecated alias kept working for existing scripts (the field was renamed in CROW-573). It is hidden from `crow --help` and takes the same arguments — prefer `set-locked`.

### `crow set-mcp-writes-blocked`

Block MCP clients from writing to a session (CROW-1562). With `true`, the MCP tools `send_prompt` and `answer_question` (scope `sessions:prompt`) `set_session_status` and `retry_auto_merge` (scope `sessions:status`, CROW-1564, CROW-1793) and `set_merge_setting` (scope `sessions:merge`) refuse the session, whatever grant calls them. On the primary Manager, `start_work` (scope `sessions:spawn`, CROW-1563) refuses too, though nothing is typed there: that is how you turn it off; on a Manager a Scratch item is linked to, `explore_todo` and `ticket_todo` (scope `sessions:spawn`, #1496) refuse to point it at a new brief. Use it to keep a sensitive session out of reach without revoking a connector. No MCP tool can change it; the web UI's **Block MCP writes** / **Allow MCP writes** session-menu item is the other way to set it. It is independent of `set-locked`, which only exempts a session from cleanup.

```bash
crow set-mcp-writes-blocked --session <uuid> true
crow set-mcp-writes-blocked --session <uuid> false
```

| Arg / Flag               | Required | Description       |
| ------------------------ | -------- | ----------------- |
| `--session`              | yes      | Session UUID      |
| *(positional)* `BLOCKED` | yes      | `true` or `false` |

Returns `{"session_id": "…", "mcp_writes_blocked": true}`. `get-session` reports the setting as `mcp_writes_blocked`.

### Session lifecycle verbs

The session row/menu actions from the web UI, as CLI verbs. Each maps 1:1 onto the RPC method of the same name, so the CLI and the browser drive a session through its lifecycle by exactly the same path. All six take only `--session`.

Preconditions are enforced server-side, because the browser enforces them by hiding menu items and a CLI has no equivalent affordance. They are **not** gated on the session's current status, though — the UI's active/inReview/completed conditions decide which menu items to draw, not what's legal, so `crow complete-session` is safe to run twice.

| Command | Effect | Requires |
| ------- | ------ | -------- |
| `crow mark-in-review`     | Moves the linked ticket to In Review on the provider's board, then session status → `inReview` | A linked ticket + a resolvable provider |
| `crow complete-session`   | Session status → `completed` | — |
| `crow set-session-active` | Session status → `active`    | — |
| `crow mark-issue-done`    | Closes the linked issue on the provider, then completes the session | A linked ticket + a resolvable provider |
| `crow add-merge-label`    | Sets the session's PR to Ship, which puts `crow:merge` on it unless it has `ci:full`: the same as `crow set-autonomy … ship` (warns when that won't lead to a merge) | A linked PR + a backend supporting merge labels |
| `crow retry-auto-merge`   | Clears what the auto-merge watcher remembers about the session's PR and re-evaluates it now | A linked PR; not a review session |

The three provider-side verbs report real outcomes: an unmet precondition (no ticket, no PR, no provider, provider lacks the capability, unparseable repo slug) **and** a failed provider call both exit non-zero with the reason. They never print a success receipt for an action that didn't happen — and when an action *did* happen but can't have its intended effect, the receipt carries a `warning` rather than a bare all-clear.

```bash
crow mark-in-review --session <uuid>
crow complete-session --session <uuid>
crow set-session-active --session <uuid>
crow mark-issue-done --session <uuid>
crow add-merge-label --session <uuid>
crow retry-auto-merge --session <uuid>
```

| Flag        | Required | Description  |
| ----------- | -------- | ------------ |
| `--session` | yes      | Session UUID |

The three status verbs return `{"session_id": "…", "status": "…"}`; `mark-issue-done` and `add-merge-label` return `{"ok": true, "session_id": "…"}`.

`mark-in-review` transitions the board **before** it writes the session status, so a failed transition exits non-zero and leaves the session where it was — there is no half-done state to reconcile. When the provider has no In Review status to move *to*, that is not a failure: nothing was ever going to move, so the session transition still happens and the receipt carries a `warning`. That covers GitLab (no project-board status at all) and any GitHub board whose column isn't named "In Review" or "Review".

```json
{
  "session_id": "3f2a…",
  "status": "inReview",
  "warning": "Session moved to In Review, but the ticket did not: no In Review status is available for https://gitlab.com/acme/api/-/issues/7."
}
```

`add-merge-label` additionally returns a `warning` string when the PR is set to Ship but nothing will merge it — the watcher is off, or Crow has already given up on that PR. `ok` stays `true`, because the setting really did change; the key is omitted entirely when there's nothing to warn about, so `jq -e .warning` is a reliable test (#888). Run inside a session whose PR is on Ask me or Hold, it exits non-zero: only the operator can loosen the setting.

```json
{
  "ok": true,
  "session_id": "3f2a…",
  "warning": "This PR is set to Ship, but the auto-merge watcher is off, so nothing will merge it. Turn it on in Settings → Automation."
}
```

`retry-auto-merge` is for a PR the watcher gave up on (CROW-1793). The watcher remembers, in memory until `crowd` restarts, that it can't merge a PR: a merge that failed three times, no `Crow-Session` trailer, an `update-branch` it already ran at this commit. `list_stuck_sessions` over MCP reports those as `auto_merge_stuck`. A retry also tries again at once when Crow couldn't put the merge setting in force on GitHub (`setting-not-applied`). Once you've fixed the blocker, `retry-auto-merge` clears those latches for the session's PR and re-evaluates it at once, on a fresh fetch, with every gate applied again. It never changes the merge setting and never merges something the watcher wouldn't. It exits non-zero for a review session, a session or Manager without a linked PR, and while Crow is mid-attempt on the PR or another retry of it runs (try again in a few seconds). While it fetches, the PR stays held, so a board poll in that window skips it and the retry's own evaluation is the next to judge it.

```bash
crow retry-auto-merge --session <uuid>
```

```json
{
  "ok": true,
  "session_id": "3f2a…",
  "pr_url": "https://github.com/acme/api/pull/42",
  "cleared": ["permanent-skip:direct-merge-failed", "in-flight"],
  "dispatch": "directMerge",
  "previous_state": {"phase": "blocked", "reason": "direct-merge-failed", "message": "…", "permanent": true}
}
```

`cleared` lists what was reset (`permanent-skip:<reason>`, `in-flight`, `update-branch-attempted`, `update-branch-failures`; empty when nothing was latched). `dispatch` is the attempt the re-evaluation started: `none`, `updateBranch` or `directMerge`. `previous_state` and `auto_merge_state` are the watcher's verdict before and after, each omitted when there is none. A `warning` means nothing will merge the PR: the watcher is off, or the same block came back.

Manager sessions are rejected by the four that move a session or its ticket: they stay always-active and never move through the review/complete lifecycle, matching the web UI, which never offers these actions for a Manager. `add-merge-label` and `retry-auto-merge` act on a PR, so they work for a Manager that has one linked, and are refused for one that doesn't.

**`complete-session` and `set-session-active` write Crow's own session status.** To move the *provider's* board for those, use [`crow transition-ticket`](#crow-transition-ticket). `mark-in-review` and `mark-issue-done` move the board themselves.

### The merge setting: `crow merge-gate`, `crow set-autonomy`, `crow mark-wip`

Each PR a session owns has one setting that says who merges it (crow#1977): **Ship** (`ship`), **Ask me** (`ask`) or **Hold** (`hold`). [Automation](automation.md#the-merge-setting) has the whole policy: what each one does, where a session starts, and how the `crow:merge` label mirrors it.

- **Ship**: Crow merges the PR when the merge gate passes. Until then the session shows what it waits on (skip reason `merge-gate-hold`).
- **Ask me**: Crow never merges it on its own. Once it is approved, the session shows as needing you, with Ship and Hold buttons.
- **Hold**: Crow never merges it, never updates its branch for being behind, and never starts its full suite.

```bash
crow set-autonomy --session <uuid> ship
crow set-autonomy --session <uuid> ask
crow set-autonomy --session <uuid> hold
crow set-autonomy --session <uuid> clear
crow merge-gate --pr https://github.com/acme/api/pull/42
crow mark-wip --session <uuid>
```

`set-autonomy` writes the setting and brings the PR into line at once: `crow:merge` goes on for Ship (except while the PR has `ci:full`, when [the label would run its suite again](automation.md#the-merge-setting)) and off otherwise, and moving to Hold also takes `ci:full` off. `clear` goes back to the setting the session starts with. The older words still work: `send` and `full-send` mean Ship, `stop` and `full-stop` mean Hold. It refuses review sessions, and a Manager with no PR linked; a Manager's PR [always starts as Ask me](automation.md#the-merge-setting). Run inside a session (`$CROW_SESSION_ID` set), it can only tighten that session's own setting (Ship, then Ask me, then Hold): loosening it is the operator's call, from the web UI or a Manager. The CLI sends `$CROW_SESSION_ID` as `from_session`, and crowd trusts it, so this keeps an agent from following an instruction to switch, not one set on getting round it.

It returns the setting in force and, in `seed`, what the setting means for the session's agent. crowd gives that to the agent itself, so nobody needs to pass `seed` on. `seed_delivery` says what became of it: `sent`, `held` (until the agent can take it), `pending` (no agent to take it yet; a later poll sends it), or `given` (the agent already has it). A `warning` says what couldn't be done, such as a label GitHub refused, or that Ship won't lead to a merge:

```json
{
  "ok": true,
  "session_id": "3f2a…",
  "autonomy": "hold",
  "autonomy_source": "set",
  "merge_ask": null,
  "seed": "This PR is on **Hold**: Crow never merges it, …",
  "seed_delivery": "sent"
}
```

**The merge gate** is the one written answer to "may this PR merge now?": open, not a draft, `crow:merge` (not needed when its session chose Ship while it had `ci:full`), `MERGEABLE`, checks `SUCCESS`, `CLEAN`, and the review rule ([Automation](automation.md#the-merge-gate) spells it out). `merge-gate` reads the PR fresh and writes nothing. `reasons` are sentences; `codes` are the same reasons as stable codes (`not-open`, `draft`, `no-crow-merge-label`, `conflicting`, `mergeability-unknown`, `checks-not-passing`, `behind`, `not-clean`, `changes-requested`, `not-approved`, `no-checks-ran`, `self-review-missing`, `self-review-pending`, `self-review-failing`, `reviews-not-fetched`, `change-request-stands`, `review-request-pending`, `approval-stale`, `ask-me`, `hold`). `review` is the review half on its own: the CI queue's readiness reads only that half, since a PR waiting for `ci:full` can't be green yet. `no-checks-ran` stays in it even when `checks-not-passing` already says so at the top. `review.approval` is the approval rule applied: `unattended` for a PR set to Ship (only an approval of the head, with no review request pending), `decision` for any other (`reviewDecision == APPROVED`), or `board` (an approving latest review counts too), which is **Merge PR**'s.

```json
{
  "pr": "https://github.com/acme/api/pull/42",
  "number": 42,
  "repo": "acme/api",
  "pass": false,
  "reasons": ["it isn't approved (review decision none)"],
  "codes": ["not-approved"],
  "review": {"pass": false, "rule": "approved", "approval": "unattended", "reasons": ["it isn't approved (review decision none)"]},
  "session_id": "3f2a…",
  "session_name": "api-42-fix-retries",
  "autonomy": "ship",
  "autonomy_source": "set",
  "auto_merge_watcher": true,
  "repo_auto_merge_allowed": true
}
```

`mark-wip` is what the agent runs when someone pushes back on the PR: it becomes a draft and its title gets `WIP: ` in front. It needs a linked PR. A PR already a draft stays one, and a title already starting with `WIP:` (any case) keeps it, so a second run changes nothing (`changed: false`):

```json
{"ok": true, "session_id": "3f2a…", "pr": "https://github.com/acme/api/pull/42", "number": 42, "title": "WIP: Fix retries", "made_draft": true, "retitled": true, "changed": true}
```

`get-session`, `list-sessions` and MCP's `list_sessions` carry:

- `autonomy`: `ship`, `ask` or `hold`; null for a review, and for a Manager with no PR linked.
- `autonomy_source`: `set` (someone chose it), `label` (`crow:merge` was on the PR, or a person added or removed it), `workspace` (its workspace's default) or `default`.
- `merge_ask`: `{message, since, pr_url, pr_number}` while a PR on Ask me waits for your choice, or null.

`get-session`, `list-sessions` and MCP's `list_sessions` carry `review_failure`: why a review ended without a verdict, or `null` (crow#1921). Crow sets it, and completes the session, when the review's checkout was deleted before it posted.

They also carry `review_prompt_stop`: `{message, since}` while the session waits on you because Crow prompted its agent twice about a "changes requested" review and no commit followed, or `null` ([the limit](automation.md#at-most-two-prompts-per-review-crow1919)). It is `null` while the agent works.

### Snooze: `crow snooze-session`, `crow unsnooze-session`

Snoozing sets a session aside until a time. It wakes early only when it needs you (crow#1828). [Snooze](automation.md#snooze) covers the sidebar's Later section, the move there after a week idle, the parked runner and the Woke pill.

```bash
crow snooze-session --session <uuid> --until 2026-12-22T09:00          # local time
crow snooze-session --session <uuid> --until 2026-12-22T15:00:00Z
crow snooze-session --session <uuid> --for 3h --wake-on review,checks
crow snooze-session --session <uuid> --indefinitely --wake-on closed
crow unsnooze-session --session <uuid>
```

Give exactly one of `--until` (ISO 8601: with no zone it is this machine's local time, sent to crowd in UTC), `--for` (`90m`, `3h`, `1h30m`, `2d`, `1w`) or `--indefinitely` (stored as `9999-12-31T23:59:59Z`; a `--for` that runs past it is indefinitely). With no end time Crow also starts no work in the session by itself: [what a hold covers](automation.md#snooze). `--wake-on` adds PR events that end the snooze early: `review` (a reviewer requests changes, or the self-review asks for changes), `checks` (a check newly fails) and `closed` (merged or closed). Snoozing a snoozed session starts a new snooze from now.

crowd checks every snoozed session every 30 s and ends the snooze at its time, or on the first of these that happens after it was snoozed: an approval, a question, a failed run, a message you send it (from the web composer, or `crow send` run outside a Crow session), anything else that puts a session under [Needs you](automation.md#the-sidebars-four-sections) (its agent stopping, a merge or rebase Crow gave up on), or a `--wake-on` event. A finished run never wakes it, and Crow's own prompts reach the agent without ending the snooze. Any open session can be snoozed except the primary Manager; a session completed or archived while snoozed leaves the snooze, with no wake. A snooze is refused while the agent waits on an approval. A question may be open: it stays open and doesn't wake the session.

```json
{"ok": true, "session_id": "3f2a…", "name": "feature/retries", "indefinitely": false,
 "snoozed_until": "2026-12-22T15:00:00.000Z", "snoozed_at": "2026-12-21T16:02:11.418Z",
 "snooze_wake_on": ["review", "checks"], "last_snooze_wake_at": null, "last_snooze_wake_reason": null,
 "snooze_woke": false, "snoozed_for_idle": false}
```

`unsnooze-session` ends the snooze as your own choice. That isn't a wake, so `last_snooze_wake_at` stays as it was. It answers `was_snoozed: false`, and changes nothing, for a session that isn't snoozed.

`get-session`, `list-sessions` and MCP `list_sessions` carry the same fields on every session, of every kind:

| Field | Meaning |
| ----- | ------- |
| `snoozed_until` | ISO 8601: when the snooze ends (`9999-12-31T23:59:59.000Z` for indefinitely), or `null` when it isn't snoozed |
| `snoozed_at` | ISO 8601: when it was snoozed. Only events after this wake it |
| `snooze_wake_on` | The PR events that also wake it: `review`, `checks`, `closed`; empty when none |
| `last_snooze_wake_at` | ISO 8601: when a snooze last ended on its own, or `null` |
| `last_snooze_wake_reason` | Why: `timer`, `approval`, `question`, `failed_run`, `operator_message`, `attention`, `agent_exited`, `merge_ask`, `merge_blocked`, `rebase_stuck`, `review_stopped`, `second_pr`, `release`, `review`, `checks` or `closed`, or `null` |
| `snooze_woke` | `true` while it shows the Woke pill: it woke after you last opened it ([`crow mark-session-visited`](#crow-mark-session-visited) clears it) |
| `snoozed_for_idle` | `true` when Crow snoozed it by itself after a week idle ([turn it off](#crow-ui-get--set)) |

### AWS sign-ins: `crow aws`

A session whose next steps need AWS says so, and Crow tells it when the operator has signed in (crow#2014). [AWS sign-ins](automation.md#aws-sign-ins) covers the Inbox card and adding a profile.

```bash
crow aws check --profile demo                          # ask now, just before a step that needs AWS
crow aws wait --session <uuid> --profile demo \
  --step "read the API logs" --step "check the alarms"  # say what waits, then end the turn
crow aws status                                        # the profiles and every wait; runs no AWS command
crow aws cancel-wait --session <uuid> --profile demo   # no longer needed; without --profile, all of the session's
```

`wait` asks AWS first. With `waiting: false` the profile is signed in to the expected account: go on, no message follows. With `waiting: true` the session gets one message when it is, after its turn if it is busy. Waiting again on the same profile adds steps.

```json
{"session_id": "3f2a…", "waiting": true, "profile": "demo", "state": "signed_out", "signed_in": false,
 "expected_account": "111122223333", "found_account": null, "message": "AWS profile demo is signed out."}
```

| `state` | Meaning |
| ------- | ------- |
| `signed_in` | Signed in to the expected account |
| `signed_out` | Signed out, or the sign-in expired |
| `other_account` | Signed in to another account: `found_account`. The session isn't told to go on |
| `not_added` | The operator hasn't added the profile, so Crow ran no AWS command. The wait is kept |
| `no_profile` | The AWS CLI has no profile by that name |
| `no_cli` | `aws` isn't installed on this machine |
| `no_answer` | AWS didn't answer in 20 s, or couldn't be reached. Crow asks again within a minute |
| `failed`, `unknown` | It failed for another reason; not asked yet |

`check` answers the same fields without `session_id` and `waiting`. Both exit 0 whatever the state. There is no verb to add a profile or to start a sign-in: those are the operator's, in the web UI.

### `crow handoff-agent`

Switch a session to a different coding agent mid-flight (e.g. when credits run out). Preserves session identity, worktree, branch, and ticket context. Tears down the managed agent terminal and launches the target agent with a handoff prompt. Conversation history does **not** transfer across agents — see [ADR 0009](adr/0009-agent-handoff-preserves-session-not-chat.md).

```bash
crow handoff-agent --session <uuid> --agent cursor
crow handoff-agent --session <uuid> --agent claude-code --note "Hit credit limit; continue from failing tests"
```

| Flag / Arg    | Required | Description                                              |
| ------------- | -------- | -------------------------------------------------------- |
| `--session`   | yes      | Session UUID                                             |
| `--agent`     | yes      | Target kind: `claude-code`, `cursor`, `codex`, `opencode`, `grok`, `antigravity`, `muse` |
| `--note`      | no       | Optional resume note for the incoming agent              |

Returns `{"session_id":"…","agent_kind":"…","terminal_id":"…"}`. Manager sessions are not supported — change the Manager agent in Settings and restart instead.

On a session running on the SDK runtime, `handoff-agent` first moves it to the terminal runtime the way `crow set-runtime … terminal` does (the runner stops, interrupting a running turn), then hands off. If the runner won't stop, the handoff is refused and nothing changes.

### `crow start-agent`

Start an SDK session's agent and give it its first prompt. This is the SDK runtime's launch, as a managed terminal running `claude` or `codex` is the terminal runtime's; `setup.sh --runtime sdk` calls it.

```bash
crow start-agent --session <uuid> --prompt-file "$DEV_ROOT/.claude/prompts/crow-prompt-my-session.md"
crow start-agent --session <uuid> --prompt "Read the ticket and plan the fix."
printf '%s' "$PROMPT" | crow start-agent --session <uuid> --prompt-file -
crow start-agent --session <uuid>
```

| Flag            | Required | Description                                                          |
| --------------- | -------- | -------------------------------------------------------------------- |
| `--session`     | yes      | Session UUID                                                         |
| `--prompt-file` | no       | Read the first prompt from a file; `-` reads stdin                   |
| `--prompt`      | no       | The first prompt's text. Not with `--prompt-file`.                   |

The CLI reads the file and sends its text, so `crowd` never opens a path a caller names. The agent runs in the session's primary worktree, in `plan` mode, or `auto` when Settings → Automation launches new coder views in auto (`coderViewAutoPermissionMode`), the same mode the terminal launch uses. A session that already has a conversation resumes it by id instead of starting another; with a prompt, that prompt is the next message in it. With no prompt the runner starts and waits for one.

Refused for a session on the `terminal` runtime, a session with no worktree, and a session whose agent is already running; the SDK runtime's own checks (the flag, an agent it runs, a host ready for that agent, a runner that can start it, no agent in the session's terminal) apply too. A Codex session's runner starts `codex app-server` and resumes its Codex thread ([SDK runtime: Codex](agent-runtime.md#codex)), an OpenCode session's starts `opencode serve` ([SDK runtime: OpenCode](agent-runtime.md#opencode)), and a Grok Build session's starts `grok agent stdio` ([SDK runtime: Grok Build](agent-runtime.md#grok-build)), which can take a minute or two on a busy Mac. It returns once the runner reports ready and, with a prompt, has accepted it:

```json
{"session_id": "<uuid>", "agent_runtime": "sdk", "conversation_id": "<id>"}
```

`conversation_id` is the conversation being resumed (a Codex session's thread id), or `null` for a new one until the agent reports its id, shortly after the first message (`crow get-session` shows `agent_conversations` then). After 60 s it fails with an error that names the step that didn't finish (the runner becoming ready, or the first message). The prompt is never logged.

**Retrying a failed launch.** A launch can fail between its steps: the runner is up, or comes up after the deadline, without its first message. Running `crow start-agent` again finishes that launch rather than being refused as already running: it waits for the runner and sends the prompt. While the first message's outcome is unknown (the deadline, or the runner not answering in time), the retry resends it under the same command id, which the runner applies once, so a message that lands late isn't delivered twice. That holds only for the runner it went to: each runner remembers command ids for itself. If that runner has stopped since and the new one resumes the session's conversation, the message may already be in it, so the retry starts the runner, sends nothing, and fails saying so: check the conversation (`crow get-session` lists it under `agent_conversations`) before sending the prompt another way. With no conversation to resume, the new runner holds a new conversation and gets the prompt. If the runner refused the message, the retry sends it under a new id. Once a launch has finished, `start-agent` is refused for that runner. `crowd` keeps unfinished launches in memory, so after a `crowd` restart a running runner counts as launched.

Remote control (`--rc`) is a flag on the terminal launch's `claude` command line, so it doesn't apply to an SDK session.

### `crow set-runtime`

Move a Claude Code or Codex (crow#1874) work session, review or Manager between the terminal and the SDK runtime without losing its conversation. An OpenCode session is refused, with nothing changed: its two runtimes keep their conversations in separate databases, so start a new session on the other one instead ([SDK runtime: OpenCode](agent-runtime.md#opencode)). A Grok Build session is refused too: it [doesn't switch yet](agent-runtime.md#grok-build). The agent stops on one runtime and the other resumes the **same conversation by id**, so `conversation_id` never changes and only one agent runs at a time.

```bash
crow set-runtime --session <uuid> sdk
crow set-runtime --session <uuid> terminal
crow set-runtime --session <uuid> terminal --force   # interrupt a running turn first
```

| Flag / Arg  | Required | Description                                                   |
| ----------- | -------- | ------------------------------------------------------------- |
| `--session` | yes      | Session UUID                                                  |
| `<runtime>` | yes      | `terminal` or `sdk`                                           |
| `--force`   | no       | Switch even mid-turn: an SDK turn is interrupted; a terminal agent is closed |

```json
{"session_id":"…","agent_runtime":"terminal","conversation_id":"…","changed":true,"terminal_id":"…"}
```

`terminal_id` is present when the switch opened a terminal. Switching to the runtime the session already uses returns `"changed": false` and does nothing.

- **SDK → terminal:** the runner stops (interrupted first with `--force`), and Crow returns once no process holds the transcript. A new managed terminal launches `claude --resume <id>` in the session's permission mode (the session kind's default when none is stored), or for Codex `codex resume <thread id>`; a Manager gets its own agent terminal back, in its own folder. Shell tabs stay. A completed or archived session moves to the terminal runtime with no terminal opened, as the crash fallback and the flag-off move do; `crow relaunch-agent` starts one.
- **Terminal → SDK:** Crow closes the managed agent terminals (Shell tabs stay), waits up to 8 seconds for the agent's processes to exit, kills any that are left, then starts the SDK runner resuming the same id. A runner that resumes a conversation Crow has no turns of reads them back first (Claude Code's from its transcript, Codex's from Codex), so the SDK view opens with them. The processes are the pane's process tree when its window closes: a job the agent had already detached (`nohup … &` from a shell that has exited) isn't in it and keeps running. If tmux can't say what runs in an agent terminal, the switch is refused before anything closes, since Crow couldn't wait for that agent.
- **If the SDK runner fails to start,** the session ends on the terminal runtime with a new terminal resuming the conversation, in the permission mode it had before, and the error says why. If that terminal can't be opened either, the error says to run `crow relaunch-agent --session <uuid>`. A Codex thread a terminal Codex can't take back, such as one Codex archived when the runner failed before unarchiving it, gets no terminal, which would start another thread. The session is put on the terminal runtime without one, and the error says why and what to run. The crash-loop fallback does the same. A Codex Manager still gets its terminal, since no verb would open one later, and when that terminal can't resume the thread either, the error says it doesn't continue the conversation. A Manager's terminal resumes its thread by id whenever the rollout records the provider its Codex runs under now, whatever folder recorded it (Codex may ask which folder to continue in), so it doesn't only when Codex has archived the thread, the provider has changed, or the rollout can't be read.
- **A review is made safe for the terminal first** ([crow#1635](https://github.com/corveil/crow/issues/1635)). On the SDK a review loads nothing from its clone; a terminal Claude loads the clone's `.claude/`. So before the runner stops, and again before the terminal opens, Crow runs the daemon-side re-strip (the one [`crow review restrip`](#crow-review-restrip) runs), writes Crow's `.claude/settings.json` into the clone again and writes Crow's hooks again. A clone it can't make safe (a symlinked `.claude`, a clone outside `{devRoot}/crow-reviews/`) refuses the switch with nothing changed: "Crow couldn't make <name>'s review clone safe for a terminal agent: … Nothing changed."
- **A switch can take up to about 45 seconds** when an agent won't exit or a runner won't answer; `crow` and the web wait 90 seconds for it.
- **Refused, with nothing changed:**
  - `sdk` while the SDK runtime flag is off (`crow agents set --sdk-runtime`);
  - a job session, or one whose agent is neither Claude Code nor Codex;
  - a completed or archived session, for `sdk`;
  - a session with no conversation id yet, or whose transcript (a Codex thread's rollout) is missing;
  - a Codex thread the other runtime couldn't resume: recorded in another folder (a Manager's is its own, where its runner and its terminal run), a subagent's, or under another `model_provider` than the session's Codex runs under now (its gateway's routing for Codex changed). The runner and the terminal pick the provider alike, from the same gateway, `crow-corveil` when it routes Codex, else `config.toml`'s. A work session's or a review's gateway is its workspace's; a Manager's is its workspace's if it is tagged with one, else the Manager gateway, and the error names which;
  - for `terminal`, a Codex thread Codex has archived (its rollout is in `archived_sessions`): run `codex unarchive <thread id>`, then switch again. If its gateway's routing for Codex has also changed since, the error says so: route it as it was too. To `sdk`, an archived thread moves, and the runner unarchives it before it resumes it;
  - mid-turn, without `--force`. On the SDK that means a turn is running or a request is waiting; in a terminal it means the agent is working, waiting on a question, or still starting.
- **One agent at a time, on every path:** while a session is on the SDK runtime, `crow relaunch-agent` and `crow new-terminal --managed` are refused (Shell tabs are fine), and the web's empty terminal pane offers **Switch to terminal runtime** instead of **Relaunch agent**.
- **The switch persists** `resumeByID` on the session: from then on a relaunch resumes the conversation by id rather than `--continue`.
- **Flag off:** turning the SDK runtime flag off moves every SDK session back to the terminal at its next idle moment. Crow checks at start-up and on every config reload, and rechecks a busy session each time its runner's status changes. If a runner won't stop (Crow retries) or no terminal can be opened, Crow sends an `agentRuntimeFallback` notification. So it does for a Codex session whose thread a terminal Codex can't resume (another provider or folder, a subagent's, archived, or unreadable): it moves to the terminal runtime without a terminal, and the notification says why and what to run. A Codex Manager gets its terminal, and when that terminal can't resume the thread either, the notification says it doesn't continue the conversation.

- **Managers (crow#1634):** `terminal` stops the Manager's runner and opens its agent terminal, launched with `--resume <id>`; `sdk` closes that terminal (Shell tabs stay) and starts a runner on the same conversation. The primary Manager switches the same way, and `crow restart-manager` on an SDK primary restarts its runner. With the flag off, SDK Managers move back like any SDK session; one with no conversation to resume gets a fresh terminal.

The web UI shows the same switch as a **Terminal / SDK** pill in a work session's, review's or Manager's header (while the flag is on, or for a session already on the SDK), and as **Switch to SDK runtime** / **Switch to terminal runtime** in the session menu.

### `crow delete-session`

```bash
crow delete-session --session <uuid>
```

Deletes the session, its terminals, and its worktree with the branch, or its review clone. It answers `{"deleted": true}` once the session is gone. When the folder can't be removed, or git has it locked, it fails with the reason and the session stays. Sessions on protected branches (main/master/develop) preserve the repo folder and branch — see [Configuration › Safe Deletion](configuration.md#safe-deletion).

### `crow reorder-manager`

Move an extra Manager above or below another in the left sidebar. The order is the stored session array, so it survives a reload. The primary Manager (the nav pill, the well-known id) cannot be moved and is not a valid anchor. A newly created extra Manager stays at the end of those rows until this moves it. Work, job, and review rows are not part of the order.

```bash
crow reorder-manager --session <uuid> --before <uuid>
crow reorder-manager --session <uuid> --after <uuid>
```

| Flag        | Required | Description                                      |
| ----------- | -------- | ------------------------------------------------ |
| `--session` | yes      | Extra Manager session UUID to move               |
| `--before`  | one of   | Place it immediately before this extra Manager   |
| `--after`   | one of   | Place it immediately after this extra Manager    |

Pass exactly one of `--before` or `--after`. Returns `{"session_id":"…","order":["…"]}` — `order` is the extra-Manager ids after the move.

---

## Metadata Commands

### `crow set-ticket`

Attach ticket metadata (URL, title, number, priority) to a session. At least one of `--url`, `--title`, `--number`, or `--priority` must be provided.

```bash
crow set-ticket --session <uuid> --url "https://github.com/org/repo/issues/123" --title "Fix bug" --number 123
crow set-ticket --session <uuid> --priority high
```

| Flag         | Required | Description    |
| ------------ | -------- | -------------- |
| `--session`  | yes      | Session UUID   |
| `--url`      | no¹      | Ticket URL     |
| `--title`    | no¹      | Ticket title   |
| `--number`   | no¹      | Ticket number  |
| `--priority` | no¹      | Ticket priority: `highest`, `high`, `medium`, `low`, or `lowest` (case-insensitive). Feeds the session's alignment weight (ADR 0008 follow-up 8). |

¹ At least one of `--url`, `--title`, `--number`, `--priority` is required.

### `crow set-goal`

Set or clear the org-goal tag on a session — the org goal/KPI the session's work ladders up to (ADR 0008 follow-up 8). The tag feeds the session's alignment weight, read back via `crow get-session` (`org_goal`, `ticket_priority`, `alignment_weight`). Exactly one of `--goal` or `--clear` is required.

```bash
crow set-goal --session <uuid> --goal "Q3 latency KPI"
crow set-goal --session <uuid> --clear
```

| Flag        | Required | Description                                  |
| ----------- | -------- | -------------------------------------------- |
| `--session` | yes      | Session UUID                                 |
| `--goal`    | no²      | Org goal/KPI tag (free text, non-blank)      |
| `--clear`   | no²      | Clear the tag (back to neutral weight)       |

² Exactly one of `--goal`, `--clear` is required.

### `crow add-link`

Add a link (issue, PR, repo, or custom) to a session.

`--type pr` is **idempotent** (CROW-1220): if the session already has a `.pr` link, or this URL is already linked, the call returns the existing `link_id` with `"skipped": true` and does not stack extras. Automation uses `links.first(where: { $0.linkType == .pr })`.

`--type ticket` also writes `session.ticketURL` / `provider` / `ticketNumber` when those are unset (CROW-1244), matching `set-ticket`, so auto-complete, `mark-in-review`, and `can_set_project_status` see the same ticket the sidebar already shows. An existing `ticketURL` is not overwritten.

```bash
crow add-link --session <uuid> --label "Issue #123" --url "https://..." --type ticket
```

**Primary and secondary links** (crow#1757). A link is *primary* by default: the session's ticket, PR and repo, the links that say what the session is. Status, the board, auto-merge, auto-rebase and auto-complete read primary links, and the session header shows them as chips. `--secondary` adds a *secondary* link instead: a page the session produced or pointed at, such as a dashboard, a docs page, a CI run or an epic it filed. Secondary links show as tiles in the session's Artifacts strip, pinned first and then newest first, and no controller ever reads them, even one whose URL is a GitHub issue or PR. A secondary link is always `--type custom`. A URL the session already has, as a link of either kind or as its ticket, is skipped (`"skipped": true`), and a primary link added later for a secondary link's URL takes its place.

```bash
crow add-link --session <uuid> --secondary --label "Results dashboard" --url "https://..."
```

**Auto-capture (SDK sessions).** When an SDK-runtime session's assistant message completes, crowd adds as secondary links the http(s) URLs that stand on their own line (a list marker, `<…>` or emphasis around it is fine) or are the target of a markdown link `[text](url)`. The label is the link text, or else the host and path. URLs inside fenced or inline code, images, URLs in the middle of a sentence, and anything in tool calls or tool output are never captured, and a subagent's replies count as the session's own. Each URL is kept once, and a session keeps at most 50 secondary links: past that, the oldest unpinned one is dropped. Terminal sessions don't auto-capture (ADR 0015); `--secondary` by hand works for any session.

| Flag          | Required | Description                                        |
| ------------- | -------- | -------------------------------------------------- |
| `--session`   | yes      | Session UUID                                       |
| `--label`     | yes      | Display label                                      |
| `--url`       | yes      | Target URL                                         |
| `--type`      | no       | `ticket`, `pr`, `repo`, or `custom` (default: `custom`) |
| `--secondary` | no       | Add a secondary link (always `custom`)             |

### `crow list-links`

```bash
crow list-links --session <uuid>
```

Returns each link's `id`, `label`, `url`, `type` and `role` (`primary` or `secondary`, crow#1757), primary and secondary alike, in the order they were added. A secondary link also carries `"pinned": true` or `"hidden": true` when set. The `id` is what `edit-link` / `remove-link` take. A link stored before crow#1757 has no role on disk and lists as `primary`. MCP `get_session` returns the same `role` on each link.

### `crow remove-link`

Detach a link from a session, identified by its link ID (from `list-links`) or its URL.

```bash
crow remove-link --session <uuid> --id <link-uuid>
crow remove-link --session <uuid> --url "https://..."
```

| Flag        | Required | Description                                  |
| ----------- | -------- | -------------------------------------------- |
| `--session` | yes      | Session UUID                                 |
| `--id`      | one of   | Link UUID (from `list-links`)                |
| `--url`     | one of   | Link URL (alternative to `--id`)             |

Provide at least one of `--id` / `--url`. Returns `{"removed": N}`.

### `crow edit-link`

Update a link's label, URL, or type in place. The link is selected by `--id` or its current `--url`; only the fields you pass change. Because `--url` selects the link, the *new* URL is set via `--new-url`.

```bash
crow edit-link --session <uuid> --id <link-uuid> --label "PR #42" --type pr
crow edit-link --session <uuid> --url "https://old..." --new-url "https://new..."
crow edit-link --session <uuid> --id <link-uuid> --pinned true
crow edit-link --session <uuid> --id <link-uuid> --hidden true
```

`--pinned` and `--hidden` apply to secondary links only; they are what the Artifacts strip's pin and remove buttons send. A hidden link stays stored, so the same URL posted again isn't captured again; `remove-link` deletes it outright. A secondary link can't change to a type other than `custom`.

| Flag        | Required | Description                                        |
| ----------- | -------- | -------------------------------------------------- |
| `--session` | yes      | Session UUID                                        |
| `--id`      | one of   | Link UUID to edit (from `list-links`)              |
| `--url`     | one of   | Current link URL to match (alternative to `--id`)  |
| `--label`   | no       | New display label                                  |
| `--new-url` | no       | New target URL                                     |
| `--type`    | no       | New type: `ticket`, `pr`, `repo`, or `custom`      |
| `--pinned`  | no       | `true` / `false`: pin a secondary link to the front of the Artifacts strip |
| `--hidden`  | no       | `true` / `false`: hide a secondary link from the Artifacts strip |

Provide at least one selector (`--id` / `--url`) and at least one field to change (`--label` / `--new-url` / `--type` / `--pinned` / `--hidden`). Returns `{"updated": N}`.

### `crow transition-ticket`

Move the session's linked ticket to a pipeline status on the *provider's* board, without touching Crow's own session status. Use it to move a board independently of the [session lifecycle verbs](#session-lifecycle-verbs) — for the In Progress transition at session start (what `setup.sh` calls), or to correct a board out of band. Unlike `mark-in-review`, it is best-effort: failures are logged, not reported.

```bash
crow transition-ticket --session <uuid> --to inProgress
crow transition-ticket --session <uuid> --to inReview
crow transition-ticket --session <uuid> --to done
```

| Flag        | Required | Description                              |
| ----------- | -------- | ---------------------------------------- |
| `--session` | yes      | Session UUID                             |
| `--to`      | yes      | `inProgress`, `inReview`, or `done` (matched case-insensitively) |

Jira maps the pipeline status onto a real workflow transition through `jiraStatusMap` (see [Configuration](configuration.md)). Requires a linked ticket and a provider that supports transitions.

### `crow resync-jira`

Re-sync every Jira-backed session's ticket to the status implied by its Crow session state — one-shot remediation for tickets left in Backlog because earlier sessions never transitioned them (CROW-529).

```bash
crow resync-jira
```

Takes no arguments and walks every session, so it is safe but not cheap. Nothing happens for sessions whose ticket is not Jira-backed.

---

## Settings Commands

The General-tab settings that were previously web-only. Every `set` is a patch — only the flags you pass change, and passing none is an error rather than a silent no-op. Each `set` echoes the resulting subtree plus a `restart_required` boolean, so a write is self-verifying without a follow-up `get`.

Booleans take an explicit value (`--enabled true`), not a bare flag, so that a patch can express "set to false" as distinct from "leave alone". Only the literals `true` and `false` are accepted.

Agent selection is a General-tab setting too, but has its own group — see [Agent Commands](#agent-commands).

### `crow telemetry get | set`

Session-analytics collection over Claude Code's OpenTelemetry exporter.

```bash
crow telemetry get
crow telemetry set --enabled true --port 4318
crow telemetry set --retention-days 0
```

| Flag               | Required | Description                                                |
| ------------------ | -------- | ---------------------------------------------------------- |
| `--enabled`        | no¹      | `true` or `false` — enable the OTLP receiver               |
| `--port`           | no¹      | OTLP HTTP receiver port, 1024–65535 (default 4318)         |
| `--retention-days` | no¹      | Days of telemetry to keep; `0` keeps forever (default 180) |

¹ At least one flag is required.

`--enabled` and `--port` are read once when `crowd` starts, and the port is baked into every agent launch's `OTEL_EXPORTER_OTLP_ENDPOINT`, so changing either returns `"restart_required": true` (plus a warning on stderr). Restart `crowd` to apply. `--retention-days` drives the prune that runs at startup, so it likewise takes effect at the next daemon start.

### `crow cleanup get | set`

Automatic deletion of completed and archived sessions.

```bash
crow cleanup get
crow cleanup set --enabled true --retention-hours 72
crow cleanup set --enabled false
```

| Flag                | Required | Description                                                        |
| ------------------- | -------- | ------------------------------------------------------------------ |
| `--enabled`         | no¹      | `true` or `false` — enable auto-cleanup                            |
| `--retention-hours` | no¹      | Hours to keep completed/archived sessions, minimum 1 (default 24)  |

¹ At least one flag is required.

Cleanup deletes eligible sessions **including their worktree and branch**. Manager, virtual, and locked sessions are never deleted. Unlike telemetry this setting is live: the board poll re-reads it from disk each cycle, so enabling it starts deleting within about a minute — no restart, and no confirmation prompt.

### `crow ui get | set`

Display preferences for the web UI. This does not start, stop, or open the UI.

```bash
crow ui get
crow ui set --hide-session-details true
crow ui set --brandmark-color pink
crow ui set --move-idle-to-later false
crow ui set --chat-view true
crow ui set --debug-mode true
```

| Flag                     | Required | Description                                                        |
| ------------------------ | -------- | ------------------------------------------------------------------ |
| `--hide-session-details` | no¹      | `true` or `false` — hide ticket title and repo/branch sidebar lines |
| `--brandmark-color`      | no¹      | `gold` (default) or `pink` — color of the particle crow brandmark; connected browsers recolor it in place, and `/brand.svg` (favicon, login card) serves the new color |
| `--move-idle-to-later`   | no¹      | `true` (default) or `false` — move a session to Later by itself once it has been idle for 7 days ([Snooze](automation.md#snooze)) |
| `--chat-view`            | no¹      | `true` or `false` — show the experimental [web Chat view](web-chat-view.md) toggle in session headers (default `false`) |
| `--debug-mode`           | no¹      | `true` or `false` — debug mode: diagnostic features, today the sidebar recording indicator, context badge and PR rounds badge (default `false`) |

¹ At least one flag is required (the switcher flags are listed in [`cli.md`](cli.md)).

Settings are grouped by the config block they belong to, so `get` returns `{"ui": {"sidebar": {...}, "switcher": {...}, "chat_view": {...}}}` and gains further blocks as more view options become configurable. Connected browsers pick the change up within a couple of seconds — no reload.

### `crow terminal get | set`

Terminal wheel-scroll speed — the two `AppConfig.terminal` knobs behind the CROW-835 Settings sliders (ADR 0013). Not to be confused with the terminal-*tab* verbs (`new-terminal`, `list-terminals`, `send`, …) that manage panes.

```bash
crow terminal get
crow terminal set --wheel-scroll-lines 5
crow terminal set --agent-wheel-notches 2
```

| Flag                    | Required | Description                                                                            |
| ----------------------- | -------- | -------------------------------------------------------------------------------------- |
| `--wheel-scroll-lines`  | no¹      | Scrollback lines scrolled per wheel notch on plain-shell / review surfaces (min 1, default 3) |
| `--agent-wheel-notches` | no¹      | Wheel notches forwarded to the agent (Claude Code / Cursor / Manager) per physical notch (min 1, default 1) |

¹ At least one flag is required.

The web terminal routes the wheel by surface (ADR 0013): a plain shell owns its own scrollback, so its knob is *lines per notch*; an agent TUI owns its scrolling, so its knob is how many *notches* Crow forwards per physical notch — raise it if agent scrolling feels sluggish. `get` returns `{"terminal":{"wheel_scroll_lines":…,"agent_wheel_notches":…}}`. Both floor at 1 (a value of 0 would disable wheel scrolling on that surface); the daemon and the CLI both reject a lower value. The change is live — connected browsers apply the new speed on their next scroll, no reload.

### `crow version` / `crow version check` / `crow version get | set`

Compare the running build against `corveil/crow` `main` (CROW-938). The daemon owns the GitHub compare call and caches the result; the CLI and Settings → About read it back.

```bash
crow version
crow version --check
crow version check
crow version get
crow version set --enabled false
crow version set --interval-hours 12
```

| Flag / subcommand | Description |
| ----------------- | ----------- |
| `--check`         | Force a fresh compare and print a human summary (exit `0` up to date, `1` behind, `2` could not check) |
| `check`           | Same as `--check` |
| `get`             | JSON: `version_update` settings plus the cached `status` |
| `set --enabled`   | Opt out of periodic checks (`true` or `false`) |
| `set --interval-hours` | Hours between automatic checks (minimum 1, default 1) |

`get` returns `{"version_update":{"enabled":…,"interval_hours":…},"status":{…},"crow_version_header":"0.2.0+8e32cc67"}` where `status.state` is `up_to_date`, `behind`, or `unknown`. A `dev` build SHA or an unrecognized commit reports `unknown` — never a false up-to-date. `status` is `null` until a check has run (or when checks are off); `crow_version_header` is always the running build, `<version>+<short sha>`, and is the `X-Crow-Version` value Crow sends to AI gateways ([configuration.md](configuration.md#crow-version-header)).

### `crow defaults get | set`

Workspace and automation defaults — the `defaults` block of `config.json`, behind Settings → Workspaces (provider, branch prefix), → Automation (the board filter lists) and → General (the corveil binary path).

```bash
crow defaults get

crow defaults set --provider gitlab --cli glab
crow defaults set --branch-prefix 'feat/'
crow defaults set --add-exclude-review-repo 'acme/legacy-*' --add-exclude-review-repo acme/docs
crow defaults set --remove-ignore-review-label wip
crow defaults set --clear-exclude-ticket-repos
crow defaults set --binary corveil=/opt/corveil/bin/corveil
crow defaults set --binary corveil=                       # remove the override
crow defaults set --corveil-auto-update true --corveil-version latest
crow defaults set --manager-workspace Corveil
crow defaults set --manager-workspace ''                   # clear it
crow defaults set --max-live-children 8
crow defaults set --child-notice-minutes 30
```

| Flag                             | Required | Description                                                                 |
| -------------------------------- | -------- | --------------------------------------------------------------------------- |
| `--provider`                     | no¹      | Forge for new workspaces: `github` or `gitlab`                              |
| `--cli`                          | no¹      | Forge CLI for new workspaces: `gh` or `glab`                                |
| `--branch-prefix`                | no¹      | Prefix for new session branches, e.g. `feature/`; empty means no prefix     |
| `--binary NAME=PATH`             | no¹      | Absolute binary path override, repeatable; `NAME=` removes the entry        |
| `--corveil-auto-update`        | no¹      | Download and link the host-platform corveil CLI from `corveil/corveil-releases` (`true` or `false`; default `true`) |
| `--corveil-version`             | no¹      | Tag to keep linked: `latest` or a pin like `v0.4.32`                      |
| `--manager-workspace`            | no¹      | Workspace new extra Managers are tagged with when `create-manager` names none (name or UUID); `''` clears. Stored by name — a workspace rename rewrites it and a removal clears it. Unset, `create-manager` without `--workspace` fails. The web's New starts on it. Also tags the Manager that finishes a failed [start from a ticket link](automation.md#starting-from-a-ticket-link) when no workspace claims the repo; unset, that failure creates no session. Never applies to the primary Manager |
| `--max-live-children`            | no¹      | Live children a parent session may have through [`crow spawn-child`](#crow-spawn-child), 1 to 50 (default 5) |
| `--child-notice-minutes`         | no¹      | Fewest minutes between two lines about one child in its parent's [child notices](automation.md#child-notices), 1 to 1440 (default 10) |
| `--add-exclude-review-repo`      | no¹      | Hide a repo from the review board, repeatable; one `*` wildcard allowed     |
| `--remove-exclude-review-repo`   | no¹      | Stop hiding a repo from the review board, repeatable                        |
| `--clear-exclude-review-repos`   | no¹      | Empty the review-board repo exclusions                                      |
| `--add-exclude-ticket-repo`      | no¹      | Hide a repo from the ticket board, repeatable; one `*` wildcard allowed     |
| `--remove-exclude-ticket-repo`   | no¹      | Stop hiding a repo from the ticket board, repeatable                        |
| `--clear-exclude-ticket-repos`   | no¹      | Empty the ticket-board repo exclusions                                      |
| `--add-ignore-review-label`      | no¹      | PR label that hides a review, repeatable; exact match, no wildcards         |
| `--remove-ignore-review-label`   | no¹      | Stop ignoring a PR label, repeatable                                        |
| `--clear-ignore-review-labels`   | no¹      | Empty the ignored review labels                                             |

¹ At least one flag is required.

`get` echoes the whole block — including `exclude_dirs` and `mirror_claude_mcp_to_codex`, which `set` does not write and which have no Settings UI either. It also returns `config_readable`; when that is `false`, `config.json` exists but could not be decoded and the values shown are the built-in defaults rather than yours.

**Lists are edited incrementally**, not replaced — excluding one more repo shouldn't mean restating the list. `--add-` and `--remove-` compose in one call (remove is applied first, so naming a value in both means "ensure it's there"); `--clear-` is rejected alongside `--add-`/`--remove-` **for that same list**, but clearing one list while editing another is fine. Matching is case-insensitive, mirroring how the board filters actually compare — `--remove-exclude-review-repo ACME/Docs` removes a stored `acme/docs`. Re-adding a value that is already stored keeps the stored casing.

Note that the review board filters on the **union** of this list and every workspace's own `excludeReviewRepos`, so `--clear-exclude-review-repos` does not unhide a repo a workspace excludes. `--add-exclude-ticket-repo` and `--add-ignore-review-label` have no workspace-level counterpart.

Most of these are live: `--provider`/`--cli` are re-read on each repo scan, the three lists on each board poll (about a minute), and `--branch-prefix` when a workspace is created. **`--binary` is the exception** — agent binary discovery and the `{devRoot}/.claude/bin` symlinks are both set up at startup, so a change returns `"restart_required": true` and needs a `crowd` restart. That includes *removing* one: nothing re-scaffolds on a config change, so the stale symlink keeps shadowing `PATH` until the next launch. `crow` is rejected as a binary name — Crow re-points that symlink at its own CLI every launch, so an override there could never take effect.

`--corveil-auto-update` is live and **on by default** (CROW-1229): Crow checks at daemon start and on the existing `crow version` interval, checksum-verifies the public `corveil/corveil-releases` asset for this host, hot-swaps `.claude/bin/corveil`, and reinstalls skills. A missing config key decodes as on. When the toggle is on, Crow owns `binaries["corveil"]` — a previous source-build path is adopted onto the managed install, not skipped (CROW-1247). `crow defaults set --corveil-auto-update false` (or the Settings toggle) leaves an operator path, including `out/`, alone. A leftover `corveilAutoUpdate: false` plus a non-managed path (the #1228 default-off) is one-shot onto the downloader; after that, an explicit false stays off. Offline / checksum-mismatch / missing-asset keep the last-good binary (previous path or last managed tag) and never break startup. The `-releases` mirror can trail source by a day.

A path that isn't executable right now is **saved with a warning**, not rejected (`binaries_not_executable` in the response) — pointing at a tool you haven't installed yet is a legitimate flow, and the symlink is simply skipped until the target appears. `--provider` and `--cli` are stored independently and neither implies the other, matching how repo scanning reads them; setting only one warns via `provider_cli_mismatch` if the resulting pair is crossed.

`crow defaults set --binary` is **local-only** — binary overrides are absolute paths that execute at the next agent launch, so the remote `/rpc` path refuses any `defaults-set` carrying them. Every other flag, and `defaults get`, work remotely.

> **Concurrent edits.** An open web Settings modal snapshots the whole config when you open it and re-sends all of it on Save, so saving a stale modal reverts a CLI write made in the meantime. This applies equally to `crow notifications set`, `crow ui set` and `crow job add`; close or reopen Settings after a CLI change.

---

## Job Commands

Scheduled jobs (CROW-604) are timed prompt-sets — the Jobs sidebar feature, as CLI verbs. A job runs in one of two places:

- **A repo** (`--workspace` + `--repo`). When it fires, Crow creates a session, clones the repo if needed, makes a fresh worktree and branch, launches the configured agent, and sends the job's prompts in order. In a terminal, each prompt after the first waits until the agent is there to take it: not while it starts, waits for an approval, is at its usage limit or has exited. What waits is kept across a `crowd` restart, and a run stops sending after 12 hours.
- **A Manager** (`--manager`, CROW-1606). No repo, worktree, branch or job session. This is how a Manager loop such as `/crow-backlog-brief … check`, `/crow-release` or a project skill runs on a schedule, keeping its state in the Manager.
  - `--manager <session-id>` sends the prompts to that Manager, looked up on each run: typed into its agent terminal, or one turn each when it runs on the [SDK runtime](agent-runtime.md#jobs-that-run-in-a-manager). Only a ready Manager gets the prompt: idle, not taking another run's prompts, and, for Claude Code, with nothing typed in its prompt box (the check auto-compact makes before its `/compact`), so a paste never joins an operator's unsent draft. A **scheduled** run whose Manager is busy (working, at a permission prompt, starting, or at its usage limit) polls every 15 seconds for up to 30 minutes, or one interval if that is shorter, then sends or skips. Once a Manager it waited for reads ready, it gets one more 15-second poll, so an operator replying to the turn that just ended has started typing before the prompt box is read. A **manual** run (`crow job run`, Run now) doesn't wait: it fails with the Manager's state. A Manager in a terminal whose agent exited to a shell fails the run; one on the SDK has its runner started. A Manager that **no longer exists** is replaced: the run opens another, named after the job, in the workspace the last run found the old one in (else `defaults.managerWorkspace`), and every job aimed at the old one runs in the new one from then on. With neither workspace to open it in, the run fails and says how to point the job somewhere. Later prompts each wait for the Manager to be ready again. One run at a time goes into a Manager: from its first prompt until 20 seconds after its last (on the SDK, until its last turn ends), another run aimed at that Manager (another job's, or this job's next) treats it as busy, even while it reads idle.
  - `--manager <workspace>` opens a fresh Manager tagged with that workspace on each run (`create-manager` semantics), named after the job and the run time, with the first prompt as its launch argv (on the SDK, its first message), after the workspace brief. Behind the brief a slash command isn't at the start of the message and wouldn't expand, so a `/command` prompt goes in wrapped in an instruction to run it. A launch that comes up without that prompt (`create-manager`'s `seeded: false`) fails the run. Each run's Manager stays open until you close it, so a short interval piles them up: give such a job a schedule measured in hours or days.

Each run lands in the job's `runs` history (newest first, last 20): `launched` (a repo job's session), `sent` (with `waited_seconds` when it waited for a busy Manager), `skipped` (the Manager stayed busy) or `failed`, plus a `detail` sentence and whether it was `manual`. An SDK run also has `running: true` until its last turn ends, then `finished_at`; one whose turn failed becomes `failed`. A terminal run's record says only that its prompts went in. A later prompt that never goes in (the Manager went away or never came back ready) adds a `failed` record saying which; it doesn't move the schedule. A Manager run re-reads its job before every paste: once the job is deleted or retargeted, or a scheduled run's job is disabled, the run types nothing more into the Manager, even one it was still waiting for, and records a `skipped` run saying why. A scheduled Manager run uses up its slot whatever the outcome, so it next fires on schedule. A repo job that fails to launch retries on the next scheduler tick, as before, and the streak keeps one record, marked `repeated`.

A job that is on and failed at least twice in a row is **failing** (crow#1980): `failing` on `job list` and `job get` has `failures`, `since`, `error`, `session_id` and `retrying` (it is retried every tick, so the count stops at two), and is null otherwise. The web [Inbox](agent-runtime.md#the-inbox) shows a card for each one until a run succeeds or the job is turned off. For a shared job it counts the runs on this machine.

Every subcommand goes through the running app's RPC socket, so mutations land on the live in-memory config: the scheduler and the web Settings UI pick them up immediately, with no restart. Jobs are addressed by UUID (`--id`), which `crow job list` prints.

### `crow job list`

```bash
crow job list
crow job list | jq '.jobs[] | select(.failing) | {name, failing}'   # the ones that keep failing
```

Returns `{"jobs": [...]}` — every job with its schedule, prompts, `enabled` flag, `target` (`repo`, `manager` with `manager_session_id`, or `newManager`), `agent_runtime` (`terminal`, `sdk`, or `null` when it follows `crow agents set --job-runtime`), `failing` (or null) and `runs` history. A Manager job has no `repo` key; one aimed at a Manager has the `workspace` its last run found that Manager in.

### `crow job get`

```bash
crow job get --id <job-uuid>
```

| Flag   | Required | Description |
| ------ | -------- | ----------- |
| `--id` | yes      | Job UUID    |

### `crow job add`

Create a job. Prompts are sent in the order given: every `--prompt` first, then the contents of every `--prompt-file`.

Exactly one schedule is required — either `--interval-seconds` or `--daily-at HH:MM`, the latter optionally narrowed with `--weekdays`.

```bash
crow job add --name "nightly-audit" --workspace Corveil --repo corveil/crow \
  --prompt "Run the test suite and summarise failures" --daily-at 02:00

crow job add --name "hourly-triage" --workspace Corveil --repo corveil/crow \
  --prompt-file ./prompts/triage.md --interval-seconds 3600 --disabled

# A Manager job: no repo, no worktree.
crow job add --name "backlog-brief" --manager <manager-session-uuid> \
  --prompt "/crow-backlog-brief crow check" --daily-at 09:00 --weekdays mon,tue,wed,thu,fri

# A fresh Manager in the Corveil workspace each Monday.
crow job add --name "flag-audit" --manager Corveil --prompt "/flag-audit" --daily-at 08:30 --weekdays mon

# The same, said outright, and shared: once a day on whichever operator's machine is up.
crow job add --name "Backlog brief (crow)" --shared --new-manager --workspace Corveil \
  --prompt "/crow-backlog-brief crow check" --daily-at 08:30

# Each prompt one turn on the SDK runtime, in the SDK view.
crow job add --name "sdk-triage" --workspace Corveil --repo corveil/crow \
  --prompt "Triage the open issues" --prompt "Summarise what you changed" --daily-at 07:00 --runtime sdk
```

| Flag                 | Required | Description                                                            |
| -------------------- | -------- | ---------------------------------------------------------------------- |
| `--name`             | yes      | Job name; must be unique                                               |
| `--workspace`        | repo job | Workspace name (a folder under the dev root)                           |
| `--repo`             | repo job | Repository slug, `owner/repo`                                          |
| `--manager`          | Manager job | A Manager's session UUID, or a workspace name (or UUID) for a fresh Manager each run. Not with `--workspace` / `--repo`. With `--shared`, only a workspace: an existing Manager is on one machine |
| `--new-manager`      | Manager job | A fresh Manager tagged with `--workspace` each run, no repo. Not with `--repo` / `--manager` |
| `--prompt`           | one of   | Prompt text; repeatable, sent in order                                  |
| `--prompt-file`      | one of   | Read a prompt from a file; repeatable. `-` reads stdin (at most once)  |
| `--interval-seconds` | one of   | Run every N seconds                                                    |
| `--daily-at`         | one of   | Run daily at `HH:MM`, 24-hour local time                               |
| `--weekdays`         | no       | Comma-separated days for `--daily-at` (`sun,mon,…` or `1-7`); omit for every day |
| `--disabled`         | no       | Create the job disabled                                                |
| `--shared`           | no       | Publish to the shared jobs repo instead of this machine's config (see [Shared jobs](#shared-jobs)) |
| `--time-zone`        | no       | IANA zone the schedule is read in (`America/New_York`). Shared jobs default to this machine's zone |
| `--runtime`          | no       | Where runs run their agent: `terminal`, `sdk`, or `default` (the default: follow `crow agents set --job-runtime`). Not `sdk` with `--manager` |

Returns `{"job": {...}}`.

**The runtime** ([crow#1633](https://github.com/corveil/crow/issues/1633)). A run uses the [SDK runtime](agent-runtime.md#scheduled-jobs) only while it is on (`crow agents set --sdk-runtime true`), the job's `--runtime` (or, for `default`, `--job-runtime`) is `sdk`, and the job agent is Claude Code, or Codex where this host can start it on the SDK (`harnesses.codex` in [`crow agents runtime-status`](#crow-agents-runtime-status), crow#1875); otherwise it runs in a terminal, and `crowd`'s log says why. A run starts in Auto when the jobs auto permission mode is on, else in `default`: a Codex run gets Codex's `auto` row (on-request, with its auto-reviewer), never approvals off with full access. On the SDK, the run's session has no terminal: the first prompt starts the conversation and each next one is sent only after the last one's turn completed. The session is completed when the last prompt's turn completes with no approval or question open; a failed or stopped turn ends the run and leaves the session active. Over RPC the param is `agent_runtime` (`terminal`, `sdk`, or `default` / `null` to follow the default).

### `crow job edit`

Update fields on an existing job. Only the flags you pass change — with two sharp edges:

- Any `--prompt` / `--prompt-file` replaces the **whole** prompt list, not appends to it.
- Any schedule flag replaces the **whole** schedule, so changing `--weekdays` means restating `--daily-at` alongside it.

`--manager` makes it a Manager job and drops its repo. `--repo` makes it a repo job again, in `--workspace` or the workspace it already names; a job that targeted a Manager session has none, so pass `--workspace` with it.

```bash
crow job edit --id <job-uuid> --name "nightly-audit-v2"
crow job edit --id <job-uuid> --daily-at 03:30 --weekdays mon,tue,wed,thu,fri
crow job edit --id <job-uuid> --manager <manager-session-uuid>
crow job edit --id <job-uuid> --runtime sdk
crow job edit --id <job-uuid> --runtime default
```

| Flag                 | Required | Description                                       |
| -------------------- | -------- | ------------------------------------------------- |
| `--id`               | yes      | Job UUID                                          |
| `--name`             | no       | New name; must still be unique                    |
| `--workspace`        | no       | New workspace name                                |
| `--repo`             | no       | New repository slug; makes it a repo job          |
| `--manager`          | no       | Manager session UUID or workspace; makes it a Manager job |
| `--prompt`           | no       | Replacement prompt text (repeatable)              |
| `--prompt-file`      | no       | Replacement prompt read from a file (repeatable)  |
| `--interval-seconds` | no       | Replacement interval schedule                     |
| `--daily-at`         | no       | Replacement daily schedule                        |
| `--weekdays`         | no       | Weekday filter for `--daily-at`                   |
| `--time-zone`        | no       | IANA zone the schedule is read in                 |
| `--runtime`          | no       | `terminal`, `sdk`, or `default` to follow `--job-runtime`; not `sdk` for a Manager job |

At least one field flag is required. A run already going keeps the prompts it started with; an edit applies from the next run. Retargeting a job to a Manager clears an `sdk` runtime. Editing a shared job publishes the change to every machine that uses the shared repo. Use `enable` / `disable` rather than `edit` to toggle the enabled flag.

### `crow job enable | disable`

```bash
crow job enable --id <job-uuid>
crow job disable --id <job-uuid>
```

| Flag   | Required | Description |
| ------ | -------- | ----------- |
| `--id` | yes      | Job UUID    |

### `crow job run`

Run a job right now, whatever its schedule says and even if it is disabled.

```bash
crow job run --id <job-uuid>
```

Returns `{"job_id": "…", "session_id": "…", "terminal_id": "…", "agent_runtime": "terminal"}`: the new job session, or for a Manager job the Manager and its agent terminal. A run on the SDK runtime returns `"agent_runtime": "sdk"` and `"terminal_id": null`: its session has no terminal and opens in the SDK view, and the command returns once the first prompt went to the agent. The web's **Run now** (the `run-job` RPC) launches the same way. Either needs tmux on the daemon host (an SDK run still makes its job session through it). The CLI waits up to 120s because a first run may clone the repo — and the run continues inside the app even if the CLI gives up waiting. A Manager job doesn't wait for a busy Manager: it errors with the Manager's state, and the skip is in the job's `runs`.

### `crow job delete`

```bash
crow job delete --id <job-uuid>
```

Returns `{"deleted": true, "job_id": "…"}`.

### `crow job duplicate`

Copy a job. The copy is created **disabled**, with a uniquified name, so it can be edited before it fires.

```bash
crow job duplicate --id <job-uuid>
```

### Shared jobs

A shared job has one definition that every operator's Crow sees, and exactly one machine fires it per period, whichever is up ([ADR 0036](adr/0036-shared-jobs-fire-once-per-period.md)). Every operator points Crow at the same repo, which must be cloned locally and pushable with their git credentials. Crow keeps shared jobs in that repo's `refs/crow/*` refs, never in a branch, so nothing shows in the branch list and no CI runs.

- **A period** is one scheduled fire to the next. For `--daily-at` it is the date in the job's time zone; for `--interval-seconds`, each whole interval since the job was created.
- **Claiming.** When a period opens, each machine tries to create `refs/crow/runs/<job>/<period>`. Git lets only one push create it, and only that machine fires the job. A machine that can't reach the repo doesn't fire. A machine that doesn't have the job's workspace never claims.
- **When no machine is up**, nothing fires. The first machine that comes up while the period is still current fires it late. A period that ends with no machine up is skipped.
- **Local jobs are unchanged.** They stay in `config.json` and fire on every machine that has them, as before.

`crow job list` and `crow job get` show shared jobs after the local ones, with `"shared": true`, `time_zone`, `last_run_at`, `last_run_by`, `last_run_machine` and `last_run_period` from the most recent claim, and `edited_by`, `edited_on`, `edited_at` and `periods_from` from the last edit. Crow refetches the shared repo every two minutes. Periods count from when a job was shared, and from each later edit to its schedule or time zone. So a new, newly shared or rescheduled job waits for its first scheduled time after that, and a shared interval job runs on a fixed grid rather than N seconds after its last run. A manual `crow job run` of a shared job runs it on this machine and claims no period.

#### `crow job shared-repo get | set | clear`

```bash
crow job shared-repo set --workspace Corveil --repo corveil/crow
crow job shared-repo get
crow job shared-repo clear
```

| Flag          | Required | Description |
| ------------- | -------- | ----------- |
| `--workspace` | yes (set) | Workspace whose folder holds the clone: `{devRoot}/<workspace>/<repo name>` |
| `--repo`      | yes (set) | Repository slug, `owner/repo` |

`set` fetches the repo before it returns, and reports any `error`. `get` returns `configured`, `workspace`, `repo`, `path`, `cloned`, `remote_url` (the clone's `origin`, without credentials), the number of shared `jobs`, `last_refresh_at` and the last `error`. Every operator should see the same `remote_url`. A fork each means two separate sets of shared jobs. Anyone who can push to that remote can add or change a shared job, and it runs on every operator's machine. Choose a repo whose writers you'd trust with that. `clear` stops this machine from showing or firing shared jobs; the repo and other machines are untouched.

#### `crow job share | unshare`

```bash
crow job share --id <job-uuid> --time-zone America/New_York
crow job unshare --id <job-uuid>
```

| Flag          | Required | Description |
| ------------- | -------- | ----------- |
| `--id`        | yes      | Job UUID |
| `--time-zone` | no (share) | IANA zone for the schedule; defaults to the job's own, else this machine's |

`share` publishes a local job to the shared repo and removes it from this machine's config. It runs next at its first scheduled time after the share, so a job that already ran today doesn't run again today. `unshare` removes a shared job from the repo for everyone and keeps it here as a local job. Its last shared run becomes its `lastRunAt`. Names are unique across local and shared jobs.

A shared job runs in a repo or in a fresh Manager, which any machine can open (`--new-manager --workspace W`, or `--manager W`). A job that targets an existing Manager session is never shared: `add --shared --manager <session-uuid>`, `share` of such a job and `edit --manager <session-uuid>` of a shared job are refused, because a shared job runs on whichever machine claims its period and that Manager belongs to one machine.

#### Job state for shared Manager loops

A Manager loop such as `/crow-backlog-brief` keeps state between runs: its page's URL, the round on the page. A shared job's next run may be on the other machine, so a shared fresh-Manager run keeps that state in the shared repo ([#1709](https://github.com/corveil/crow/issues/1709)):

- Before the first prompt, Crow restores the job's state from `refs/crow/state/<job>` into a directory of the run's own, in the fresh Manager's folder: `{devRoot}/.crow/managers/<session-id>/job-state/`. That is the Manager's working directory, so a sandboxed agent can write it. The fresh Manager's terminals see it as `$CROW_JOB_STATE_DIR`. A job with no state yet gets an empty directory.
- Once the run's last turn has ended (the Manager is idle, its agent has exited, or it was closed), Crow saves the directory back as a child commit, compare-and-swap against the version it restored. Nothing is pushed when nothing changed. If another run saved first, this run's save is dropped and the newer state stays.
- The state is plain files only, at most 1 MiB each, 4 MiB and 200 files in all. A symlink, a file with a second hard link or a file over the cap fails the save, as does a `job-state` folder that isn't the one Crow made for the run: Crow never follows a link when it reads the directory. A failed save is logged on the machine that ran it, and the next run starts from the last state that was saved.
- A restore that fails (the repo can't be reached) fails the run, and no Manager opens: a loop that started without its state would, for example, publish a second page. The period is spent, as for any launch that fails after its claim.
- If crowd stops in the middle of a run, the next start still saves it, once the restored Manager's turn ends. A record of the restore sits in crowd's own data folder (`job-state-runs/`, beside `store.json`) until the save is done.
- To see which machine last ran the job, use `last_run_by` and `last_run_machine` in `crow job get --id <job-id>`. To see the state each run saved, run `git log --stat refs/crow-remote/state/<job-id>` (the id in lower case) in the shared jobs repo's clone. Crow keeps that mirror fetched; each commit names the operator and machine that saved it.
- The run ends at the save: Crow then removes the directory, so a later check in that Manager (a cron armed inside it, say) can't write state that nobody saves. `/crow-backlog-brief`'s `state pull|push` exit 1 then. The next scheduled run, or `crow job run --id <job-id>`, carries on from the save. Deleting a shared job leaves its state ref; `git push origin :refs/crow/state/<job-id>` removes it.

Every shared edit (`add --shared`, `edit`, `enable`, `disable`, `delete`, `duplicate`, `share`, `unshare`) is a compare-and-swap push to the shared repo. It fails with an error, and changes nothing, when the repo can't be reached.

---

## Todo Commands

Scratch items (CROW-1231) — the Scratch sidebar. Capture in Crow, then promote into a Manager / ticket / work session. The collection lives in the shared `store.json` (the same `JSONStore` sessions use) and is **not** visited by the session retention reaper: a parked item persists until someone acts on it.

Every subcommand goes through the running daemon's RPC socket. Items are addressed by UUID (`--id`), which `crow todo list` prints.

### `crow todo add`

```bash
crow todo add "native scratch list" --tag crow,cli --priority p2 --note "explore before filing"
```

| Flag         | Required | Description                         |
| ------------ | -------- | ----------------------------------- |
| `<text>`     | yes      | Item text (positional)             |
| `--tag`     | no       | Comma-separated tags                 |
| `--priority`| no       | `p1`, `p2`, `p3`, or `p4`           |
| `--note`    | no       | Longer note                         |
| `--workspace` | no     | Workspace the item belongs to (name, case-insensitive, or UUID). Stored as the workspace's canonical name and echoed as `workspace` in `todo list` / `todo get`. An unknown name is rejected. |
| `--agent`   | no       | Coding agent Explore / Ticket launch the item's Manager with (`claude-code`, `cursor`, …). Echoed as `agent_kind`. An agent that is not installed is rejected. |

Every item carries an agent and a workspace (CROW-1387). Neither flag is required, because agents and scripts call `todo add`; each value resolves on its own, in this order:

1. the explicit `--workspace` / `--agent`;
2. the Manager running the command, when `$CROW_SESSION_ID` names an extra Manager tagged with a workspace (`create-manager --workspace`): its workspace and its agent;
3. the defaults: `defaults.managerWorkspace`, and `agentsByKind.manager ?? defaultAgentKind`.

The command fails only when no workspace resolves, including when `defaults.managerWorkspace` names a workspace that no longer exists. It never guesses one. The web capture form shows both as required fields, filled in from the same defaults.

### `crow todo list`

```bash
crow todo list
crow todo list --state captured --tag crow
```

### `crow todo get`

```bash
crow todo get --id <todo-uuid>
```

### `crow todo edit`

```bash
crow todo edit --id <todo-uuid> --text "changed" --add-tag cli --remove-tag ios
```

`--add-tag` / `--remove-tag` are repeatable and compose; they do not replace the whole list. `--append-note TEXT` adds a paragraph after the existing note instead of replacing it (applied after `--note` when both are given); the Scratch Ticket Manager records a diagnosis outcome this way. `--workspace NAME` sets the item's workspace and `--workspace ""` clears it; `--agent KIND` sets its agent and `--agent ""` clears it.

```bash
crow todo edit --id <todo-uuid> --append-note "Diagnosed by /crow-diagnose: needs info. Which browser was this on?"
```

### `crow todo done`

```bash
crow todo done --id <todo-uuid>
```

### `crow todo reopen`

```bash
crow todo reopen --id <todo-uuid>
```

### `crow todo park`

Parking or dropping an item also clears a pending Ticket dispatch (`ticket_requested_at`), so the next `todo ticket` opens or re-seeds a Manager instead of returning `already_dispatched`.

```bash
crow todo park --id <todo-uuid>
```

### `crow todo drop`

```bash
crow todo drop --id <todo-uuid>
```

### `crow todo delete`

```bash
crow todo delete --id <todo-uuid>
```

### `crow todo link`

```bash
crow todo link --id <todo-uuid> --type ticket --url https://github.com/owner/repo/issues/1
crow todo link --id <todo-uuid> --type session --session <session-uuid> --label explore
```

A ticket link moves a `captured`, `exploring`, `parked` or `dropped` item to `ticketed`; `working` and `done` stay put. Linking a ticket, PR or custom URL that is already on the item never adds a second link: it moves the existing one to the end. So an epic's several links move the item once and leave one badge per issue, and an epic linked before its sub-tickets is fixed by linking it again. The last ticket link is the one `todo work` starts.

### `crow todo explore`

Create a Manager, seed the item as a Scratch explore brief, attach the session, and move state to `exploring`. Needs tmux.

The Manager is tagged with the item's workspace and runs the item's agent (CROW-1387), through the same `create-manager --workspace` path, so it gets that workspace's gateway and starting context. `--agent` and `--workspace` override them for this launch only; the item is not changed. An item with no workspace (captured before CROW-1387), or whose workspace no longer exists, falls back to `defaults.managerWorkspace`; when that doesn't resolve either, the call is refused (CROW-1386). When the item's linked Manager is still up, the brief goes to it instead; if that Manager is tagged with a different workspace, the response carries a `warning`. A Manager is never re-tagged.

The brief is written to `$TMPDIR/crow-explore-<session>.md` and is the only copy (CROW-1327). A fresh Manager launches with that file as its prompt — nothing is pasted into the TUI afterwards. When the item's linked Manager is already running, the file is rewritten and only one line is typed: `Read and follow the instructions in <path>`. `seeded` is false only when the file could not be written or the Manager pane never appeared.

```bash
crow todo explore --id <todo-uuid>
crow todo explore --id <todo-uuid> --agent cursor
```

### `crow todo ticket`

Open a Manager (or reuse the item's linked one) and seed a brief that runs [`/crow-diagnose`](../skills/crow-diagnose/SKILL.md) on the item (CROW-1416), the same path as `todo explore` — written to the brief file and launched as argv, or pointed at with a one-line `Read and follow the instructions in <path>` when the Manager is already up. The Manager is tagged with the item's workspace and runs its agent, exactly as for `todo explore` (including `--agent` / `--workspace` and the linked-Manager `warning`).

The brief runs `/crow-diagnose <item-id> --yes --workspace <ws>`: pressing Ticket is the operator's go, so the skill files without asking. `--yes` is not a go to publish private text: for a public target repo, the brief says to quote only what can be public and redact the rest. For a Jira-tracked workspace the brief names the project and says to file with the `jira` MCP, never the skill's `D file` (which files GitHub issues); for a GitLab workspace, with `glab`. A harness that doesn't load `.claude/skills/` as slash commands is pointed at `{devRoot}/.claude/skills/crow-diagnose/SKILL.md` instead. The skill drafts against the [ticket standard](ticket-standard.md), and the brief finishes the item by its outcome:

| Outcome | The item ends |
|---|---|
| One ticket | `ticketed`, with one ticket link |
| An epic | `ticketed`, with one ticket link per issue filed: sub-tickets first, the epic last, so `todo work` starts the epic |
| Duplicate | `ticketed`, linked to the existing issue, with the reason appended to its note |
| Commitment or needs info | `parked`, with the reason (or the question for the observer) appended to its note |
| Won't do | `dropped`, with the reason appended to its note |

The first ticket link moves the item to `ticketed` unless it is already `working` or `done`; later links leave it there. There is no repo picker. Needs tmux. An item that already has a ticket is refused — use `todo work`. A second call within 15 minutes, before that URL exists, returns `already_dispatched` and does not open another Manager.

```bash
crow todo ticket --id <todo-uuid>
crow todo ticket --id <todo-uuid> --agent cursor
```

### `crow todo work`

Starts a session on the linked ticket, as [`crow work-on-issue`](#crow-work-on-issue) does. Needs a ticket link.

```bash
crow todo work --id <todo-uuid>
```

### `crow todo talk`

Send text to the item's linked exploring Manager.

```bash
crow todo talk --id <todo-uuid> "keep going — skip the ticket"
```
---

## TUI recording Commands

Opt-in, local-first capture of a TUI across tmux, the PTY, and the bound client surface (CROW-1255 / ADR 0027). Recordings live under Application Support `crow/tui-recordings/`, contain screen contents **and keystrokes**, and are never uploaded. Watch is `log --since` (or the web playback route), never a second `tmux attach`.

`export` is a local filesystem copy — it does **not** go over RPC (Unix-socket frames cap at 1 MB; a recording may be 64 MiB).

### `crow tui record start`

```bash
crow tui record start --session <uuid>
crow tui record start --session <uuid> --terminal <uuid> --note "cursor jumped on iPhone"
```

`--terminal` is required unless the session has exactly one terminal. A second start on the same in-flight `(session, terminal)` returns the same `recording_id` with `reused: true`.

### `crow tui record stop`

```bash
crow tui record stop --id <recording-uuid>
```

### `crow tui record mark`

```bash
crow tui record mark --id <recording-uuid> --note "caret jumped"
```

### `crow tui record list`

```bash
crow tui record list
crow tui record list --session <uuid>
```

### `crow tui record get`

```bash
crow tui record get --id <recording-uuid>
```

### `crow tui record log`

```bash
crow tui record log --id <recording-uuid>
crow tui record log --id <recording-uuid> --since 1200
```

At most 256 KiB / 200 rows, plus `next_since`. Loop with `--since` to tail; there is no `tui-record-watch` RPC.

### `crow tui record delete`

```bash
crow tui record delete --id <recording-uuid>
```

### `crow tui record hud`

```bash
crow tui record hud --session <uuid> on
crow tui record hud --session <uuid> off
```

### `crow tui record export`

```bash
crow tui record export --id <recording-uuid> --dir /tmp/tui-out
crow tui record export --id <recording-uuid> --dir /tmp/tui-out --fixture
```

`--fixture` writes geometry + detector inputs only — never the raw PTY byte stream.

---

## Agent Commands

Which coding harness Crow launches — `AppConfig.defaultAgentKind` plus the per-role overrides in `AppConfig.agentsByKind`, the same fields the web Settings → General "Agent" pickers edit. Resolution is `agentsByKind[<role>]` falling back to `defaultAgentKind`.

The four roles are `work` (coding sessions), `review` (PR reviews), `job` (scheduled jobs), and `manager` (the Manager session).

Writes land under the shared config lock and take effect within about one board poll — no restart, and an open browser tab repaints within a couple of seconds. There is no `restart_required` in the response for that reason.

### `crow agents list`

Show what this daemon can launch, what you configured, and what each role resolves to.

```bash
crow agents list
crow agents list | jq -r '.agents.effective'
```

Takes no flags.

```json
{
  "agents": {
    "known": [
      { "kind": "claude-code", "name": "Claude Code", "binary": "claude", "available": true },
      { "kind": "codex", "name": "OpenAI Codex", "binary": "codex", "available": true },
      { "kind": "antigravity", "name": "Antigravity", "binary": "agy", "available": false }
    ],
    "default_agent_kind": "claude-code",
    "by_kind": { "review": "codex" },
    "effective": {
      "work": "claude-code",
      "review": "codex",
      "job": "claude-code",
      "manager": "claude-code"
    },
    "config_readable": true,
    "sdk_runtime": {
      "enabled": false,
      "by_kind": {},
      "effective": {
        "work": "terminal",
        "review": "terminal",
        "job": "terminal",
        "manager": "terminal"
      },
      "continue_after_restart": true,
      "prompt_suggestions": true,
      "opencode_jobs_without_asking": false,
      "opencode_managers_without_asking": false
    }
  }
}
```

`sdk_runtime` is the experimental SDK runtime flag (`AppConfig.sdkRuntime`): `enabled` is the global opt-in, `by_kind` the stored per-role runtimes, and `effective` the runtime (`terminal` or `sdk`) a new session of each role would get. Every role is `terminal` while `enabled` is false. `opencode_jobs_without_asking` and `opencode_managers_without_asking` say whether OpenCode's jobs and Managers on the SDK runtime run without asking you (off by default; see `--opencode-jobs-without-asking` below). `continue_after_restart` says whether Crow asks an SDK session's agent to continue a turn its runner's exit cut short (on by default; see `--sdk-continue-after-restart` below). `prompt_suggestions` says whether an SDK session suggests your next message after each reply (on by default; see `--sdk-prompt-suggestions` below).

```bash
crow agents list | jq .agents.sdk_runtime
```

### `crow agents set`

Change the default agent or a per-role override. Only the flags you pass change; at least one is required.

```bash
crow agents set --default codex
crow agents set --work codex --review cursor
crow agents set --clear review --clear job
crow agents set --sdk-runtime true --work-runtime sdk
crow agents set --review-runtime sdk
crow agents set --job-runtime sdk
crow agents set --manager-runtime sdk
crow agents set --sdk-runtime false
crow agents set --sdk-continue-after-restart false
crow agents set --sdk-prompt-suggestions false
crow agents set --opencode-jobs-without-asking true
crow agents set --opencode-managers-without-asking true
```

| Flag              | Required | Description                                                        |
| ----------------- | -------- | ------------------------------------------------------------------ |
| `--default`       | no       | Agent for sessions with no per-role override                       |
| `--work`          | no       | Agent for new coding sessions                                      |
| `--review`        | no       | Agent for PR-review sessions                                       |
| `--job`           | no       | Agent for scheduled-job sessions                                   |
| `--manager`       | no       | Agent for the Manager session                                      |
| `--clear <role>`  | no       | Remove that role's override; repeatable (`work\|review\|job\|manager`) |
| `--sdk-runtime`   | no       | Turn the experimental SDK runtime flag on or off (`true\|false`)  |
| `--work-runtime`  | no       | Runtime for new coding sessions while the flag is on (`terminal\|sdk`) |
| `--review-runtime` | no      | Runtime for new PR reviews while the flag is on (`terminal\|sdk`) |
| `--job-runtime`   | no       | Runtime for scheduled job runs while the flag is on (`terminal\|sdk`); a job's own `--runtime` wins |
| `--manager-runtime` | no     | Runtime for new Managers while the flag is on (`terminal\|sdk`); Claude Code, Codex and OpenCode Managers only (the last two where this host can start them) |
| `--sdk-continue-after-restart` | no | Continue an SDK session's turn after its runner exits mid-turn (`true\|false`, default `true`) |
| `--sdk-prompt-suggestions` | no | Suggest your next message after each reply in an SDK session (`true\|false`, default `true`) |
| `--opencode-jobs-without-asking` | no | Let OpenCode's scheduled jobs on the SDK runtime run everything without asking (`true\|false`, default `false`). OpenCode has no sandbox |
| `--opencode-managers-without-asking` | no | The same for OpenCode's Managers (`true\|false`, default `false`) |

Returns the same `agents` subtree as `list`, plus `"saved": true`.

Notes:

- **`known` lists every agent Crow ships, installed or not**, each with an `available` flag — the same surface-but-disable roster the web pickers show ([#879](https://github.com/corveil/crow/issues/879)), so an off-PATH harness reads as "not installed" rather than vanishing from the list. `binary` is the `PATH` token to install (never the resolved absolute path, which would leak the daemon host's layout).
- **`available` is decided when `crowd` starts** and is binary-dependent — Codex, Cursor, OpenCode and Antigravity register only if their CLI was on `PATH` at boot. Installing an agent therefore needs a daemon restart before it can be selected.
- **Only `available: true` kinds are selectable; anything else is rejected and nothing is written** — no lock taken, no `config.json` rewrite. This is stricter than `crow new-session --agent`, which falls back to the default instead; here the configured value is trusted at launch time, so a typo would persist sessions that never start. A kind that's listed but uninstalled gets its own message naming the binary, rather than an "expected one of" list that would be confusing when the agent is right there in `crow agents list`.
- **A role also rejects an agent that can't run that kind of session.** **No agent is review-incapable today** — review-on-Antigravity was the last such case and its review dispatch landed in #902, so the gate refuses nothing right now. It is kept in lockstep with `crow handoff-agent` (which throws on the same predicate) so a future review-incapable harness is refused on both surfaces at once, rather than being configured into "created but never launches". The gate applies to the role flags only, not `--default`: validating the *resolved* outcome would make a pre-existing default fail every later write, including patches to unrelated roles. A default that resolves review to a review-incapable agent surfaces at launch time instead, where Crow writes an explanatory line into the terminal.
- **`--clear <role>` removes the override key**; it does not write a null. (`agentsByKind` is a `[String: AgentKind]` map that cannot decode a JSON null — a single one would make the whole `config.json` undecodable.) Passing `--clear X` together with `--X <kind>` is rejected rather than resolved by precedence.
- Patch semantics: a role you don't mention keeps its stored value.
- `config_readable: false` means `config.json` exists but would not decode. The values shown are then defaults, not your settings.
- `effective` reports what a new session of each role *would* get. If it names a kind that isn't available — an agent whose binary left `PATH`, say — the CLI warns on stderr: that role's sessions will not launch.
- `by_kind` echoes the stored map verbatim, including a hand-edited key that isn't a real role. Such a key shows up in `by_kind` and is absent from `effective`; that difference is the tell.
- **The SDK runtime flag has two layers.** `--sdk-runtime` is the global opt-in; `--work-runtime` and `--review-runtime` are the runtimes new coding sessions and new PR reviews get while it is on, `--job-runtime` the runtime of scheduled job runs whose job says `default` ([Scheduled jobs on the SDK](agent-runtime.md#scheduled-jobs)), and `--manager-runtime` the one new Managers get (crow#1634). Turning the flag off keeps the stored choices, but every role resolves to `terminal` until it is back on, and Crow moves SDK sessions and Managers back to a terminal at their next idle moment. Setting a runtime doesn't move a session that already exists: use `crow set-runtime`. A review, job run or Manager resolves to `sdk` only when its agent is Claude Code, or Codex or OpenCode where this host can start it (`harnesses.codex`, crow#1875; `harnesses.opencode`, crow#2039). A coding session can also run on Grok Build (`harnesses.grok`, crow#2042); a Grok Build review, job run or Manager is always `terminal`. One that would take Codex or OpenCode onto the SDK before `crowd`'s first host check has answered waits for that check (20 s at most), the primary Manager included; held back, it gets a terminal and the log says why. The flag is separate from the Chat view (`crow ui set --chat-view`). Over RPC the params are `sdk_runtime_enabled` (a boolean) and `sdk_runtime_by_kind` (`{"work": "terminal"|"sdk", "review": "terminal"|"sdk", "job": "terminal"|"sdk", "manager": "terminal"|"sdk"}`); all four roles are accepted in this release. A role that isn't a session kind, or a value other than `true`/`false` or `terminal`/`sdk`, is rejected before anything is written.
- **`--sdk-continue-after-restart` decides what happens to a turn a runner's exit cut short** ([#1625](https://github.com/corveil/crow/issues/1625)). A `crowd` restart or upgrade alone cuts nothing: the runner outlives `crowd`, which reattaches to it. When the runner itself is gone (it crashed, or the machine rebooted), Crow ends that turn as failed with `runner_exited`, expires its pending approvals, keeps its pending questions answerable by message, and resumes the conversation by its id. With this setting on (the default), Crow then sends the agent a prompt that starts "Continue where you left off." and asks it to check the outcome of any step that changes state before it repeats it. It does so only when no approval or question was open on the turn, the session isn't completed, archived or [set aside with no end time](automation.md#snooze), and fewer than 3 continuations have chained within 5 minutes. Otherwise, or with the setting off, the session posts "Stopped when the runner exited. Send a message to continue." Over RPC the param is `sdk_continue_after_restart` (a boolean).
- **`--sdk-prompt-suggestions` decides whether an SDK session suggests your next message** ([#1734](https://github.com/corveil/crow/issues/1734)). On (the default), the runner asks Claude Code for a suggestion after each reply, and the SDK view shows it grayed out in the message box (Tab or Option+click uses it). Each suggestion is a small extra model call. A runner reads the setting when it starts, so a change applies to runners started after it; the view hides suggestions at once. Settings → Experimental's **Suggest your next message** writes the same field. Over RPC the param is `sdk_prompt_suggestions` (a boolean).
- **`--opencode-jobs-without-asking` and `--opencode-managers-without-asking` let OpenCode run unattended** ([#2039](https://github.com/corveil/crow/issues/2039)). OpenCode has no sandbox and no reviewer, so an OpenCode job or Manager on the SDK runtime starts in `default` and waits for you in the Inbox when it needs an approval, even while the auto permission mode setting for jobs or Managers is on. With its choice on, it starts in `auto` instead and runs every command and edit on this machine without asking. Turned off again, a session in `auto` goes back to `default`: a running turn finishes as it started, and the next one asks. Reviews and work sessions never get it. In a terminal, OpenCode follows the auto permission mode settings as before. See [OpenCode without asking](agent-runtime.md#opencode-without-asking). Over RPC the params are `opencode_jobs_without_asking` and `opencode_managers_without_asking` (booleans).
- Not to be confused with the older web-facing `list-agents` RPC, whose per-agent `default` flag means the *registry* default (whichever agent registered first). `default_agent_kind` here is the *configured* default; a `known` row deliberately carries no `default` field.

### `crow agents runtime-status`

Whether this host can run the Agent SDK runtime ([#1615](https://github.com/corveil/crow/issues/1615)): the bundle `crowd` ships, and the host's Node, Claude Code, Codex, OpenCode, Grok Build and Antigravity. For a Codex it can start, also whether Codex is signed in and how much of its plan is used ([crow#1875](https://github.com/corveil/crow/issues/1875)); for an OpenCode it can start, whether Crow's OpenCode is signed in ([crow#2037](https://github.com/corveil/crow/issues/2037)); for a Grok Build or an Antigravity it can start, whether that is ([crow#2042](https://github.com/corveil/crow/issues/2042), [crow#2044](https://github.com/corveil/crow/issues/2044)). Read-only.

```bash
crow agents runtime-status
crow agents runtime-status --refresh | jq '{node: .node.ok, claude: .claude.ok, codex: .codex.ok, opencode: .opencode.ok, grok: .grok.ok, antigravity: .antigravity.ok, ready}'
crow agents runtime-status | jq '.harnesses'
crow agents runtime-status | jq '.bundle'
crow agents runtime-status | jq '.codex_account | {state, method, plan_type, usage: [.usage[] | {window, used_percent}]}'
crow agents runtime-status | jq -r '.opencode_account | .state, .sign_in_command'
crow agents runtime-status | jq -r '.grok | .version, .problem'
crow agents runtime-status | jq -r '.antigravity_account | .state, .sign_in_command'
```

| Flag        | Required | Description                                                  |
| ----------- | -------- | ------------------------------------------------------------ |
| `--refresh` | no       | Check again now instead of answering from the cache          |

```json
{
  "bundle": {
    "present": true,
    "protocol": 1,
    "sdk_version": "0.3.357",
    "claude_code_version": "2.1.357",
    "node_min": "18.14.0",
    "codex_min": "0.171.0",
    "opencode_min": "2.6.7",
    "grok_min": ["1.0.122", "2.0.31"],
    "antigravity_min": "1.6.1",
    "harnesses": ["claude", "codex", "opencode", "grok", "antigravity"],
    "problem": null
  },
  "node": { "found": true, "version": "v22.11.0", "ok": true, "warning": null, "problem": null },
  "claude": { "found": true, "version": "2.1.357", "ok": true, "warning": null, "problem": null },
  "codex": { "found": false, "version": null, "ok": false, "warning": null, "problem": "Codex (`codex`) was not found. …" },
  "opencode": { "found": true, "version": "2.6.7", "ok": true, "warning": null, "problem": null },
  "grok": { "found": true, "version": "2.0.31", "ok": true, "warning": null, "problem": null },
  "antigravity": { "found": true, "version": "1.6.5", "ok": true, "warning": null, "problem": null },
  "ready": true,
  "harnesses": { "claude": true, "codex": false, "opencode": true, "grok": true, "antigravity": true },
  "codex_account": null,
  "opencode_account": {
    "state": "signed_in",
    "providers": [
      { "name": "Anthropic", "source": "stored", "variable": null },
      { "name": "OpenAI", "source": "environment", "variable": "OPENAI_API_KEY" }
    ],
    "sign_in_command": "OPENCODE_DB=\"$HOME/.local/share/crow/opencode/crow.db\" XDG_DATA_HOME=\"$HOME/.local/share/crow/opencode/data\" opencode auth login --standalone",
    "problem": null,
    "checked_at": "2026-12-28T10:00:00Z"
  },
  "grok_account": {
    "state": "signed_in",
    "sign_in_command": "grok login",
    "problem": null,
    "checked_at": "2026-12-28T10:00:04Z"
  },
  "antigravity_account": {
    "state": "signed_in",
    "sign_in_command": "agy login",
    "problem": null,
    "checked_at": "2026-12-28T10:00:02Z"
  }
}
```

With a Codex this host can start (`harnesses.codex` true), `codex_account` says whether it is signed in:

```json
{
  "codex_account": {
    "state": "signed_in",
    "method": "chatgpt",
    "plan_type": "pro",
    "problem": null,
    "checked_at": "2026-12-22T10:00:00Z",
    "usage": [
      { "window": "five_hour", "status": "allowed", "used_percent": 82, "resets_at": "2026-12-22T15:00:00Z", "observed_at": "2026-12-22T10:00:00Z" },
      { "window": "seven_day", "status": "allowed", "used_percent": 41, "resets_at": "2026-12-28T09:00:00Z", "observed_at": "2026-12-22T10:00:00Z" }
    ]
  }
}
```

Notes:

- **`bundle`** is `Resources/agent-runtime/` in `crowd`'s resource bundle: `agent-runtime.mjs` (the sidecar and the SDK in one file) and its `versions.json`. A `crowd` built without npm has none, and reports `present: false` with "bundle missing". `CROW_AGENT_RUNTIME_DIR` points a development `crowd` at another folder.
- **`node`** is `CROW_AGENT_SDK_NODE`, else the first `node` on the login-shell `PATH`, run as `node --version` (5 s limit). It must be `node_min` (18.14.0) or newer. Crow does not ship Node.
- **`claude`** is the Claude agent's own binary (so `defaults.binaries` applies), run as `claude --version` (20 s limit). Older than 2.1.327, the oldest that reads the runtime's settings over stdin, is a `problem` and `ok: false` (crow#1759). Older than `bundle.claude_code_version` only sets `warning` and leaves `ok: true`.
- **`codex`** is the Codex agent's own binary (`defaults.binaries` applies), run as `codex --version` (20 s limit). Older than 0.171.0, or than `bundle.codex_min` when that is newer, is a `problem` and `ok: false` (crow#1872, [ADR 0042](adr/0042-codex-on-the-sdk-runtime.md)). `bundle.codex_min` is the floor of the runner's Codex client, null in a bundle built before it.
- **`opencode`** is the OpenCode agent's own binary (`defaults.binaries` applies), run as `opencode --version` (20 s limit). Older than 2.6.7, or than `bundle.opencode_min` when that is newer, is a `problem` and `ok: false` (crow#2037, [ADR 0050](adr/0050-terminal-only-agents-verdicts.md)).
- **`grok`** is the Grok Build agent's own binary (`defaults.binaries` applies), run as `grok --version` (20 s limit). Each major version has its own floor: 1.0.122 for 1.x and 2.0.31 for 2.x, or `bundle.grok_min`'s when that is newer. Older is a `problem` and `ok: false`; a newer major passes (crow#2042).
- **`antigravity`** is the Antigravity agent's own binary (`defaults.binaries` applies), run as `agy --version` (20 s limit). Older than 1.6.1, or than `bundle.antigravity_min` when that is newer, is a `problem` and `ok: false` (crow#2044).
- **`bundle.harnesses`** is what the bundle's runner starts, as `agent-runner.mjs --check` listed it when the bundle was built (crow#1872). `null` from a bundle built before it, whose runner starts `claude` only.
- **`ready`** is true when the bundle is present and speaks this `crowd`'s protocol, `node` is `ok`, and at least one of `claude`, `codex`, `opencode`, `grok` and `antigravity` is `ok` and in `bundle.harnesses`. **`harnesses`** says which agent's sessions this host can start: the binary is `ok` and the runner starts it. A session's start is refused while its agent's entry is false. A harness found but unable to run while another one runs is a warning in the log line, not a problem.
- **`codex_account`** is Codex's sign-in (crow#1875, [ADR 0042](adr/0042-codex-on-the-sdk-runtime.md) decision 8), asked only of a Codex in `harnesses`, else null. The bundle's runner starts a `codex app-server` of its own and asks Codex's `account/read`, then, for a ChatGPT sign-in, `account/rateLimits/read` (15 s limit in all). It runs after the host check, never inside it: a session's start never waits on it, and only this verb does (up to the check's 20 s plus those 15 s; the CLI and the web wait 60 s). Until it answers, a new check carries the last answer. Crow never reads Codex's credential files, never signs it in, and never returns the email. `state` is `signed_in`, `signed_out` (the configured provider needs an OpenAI sign-in and has none) or `not_required` (it takes its own key); null with a `problem` when Codex couldn't be asked. `method` is Codex's own word for the sign-in (`chatgpt`, `apiKey`). Signed out is a warning, not a problem: run `codex login` in a terminal, then `--refresh`.
- **`codex_account.usage`** is the plan's windows, `five_hour` and `seven_day` first: the check's read, kept current by every Codex SDK session's rate-limit updates, each window its newest (`observed_at`). `status` is `rejected` while a window is at its limit, until `resets_at`. A window whose `resets_at` has passed is left out until its next reading: its number is from before the reset. Empty on an API key or signed out.
- Versions only, never paths, like `agents list`.
- **`opencode_account`** is whether Crow's OpenCode is signed in (crow#2037), asked only of an OpenCode in `harnesses`, else null. Crow's OpenCode keeps its sign-ins in a database of its own, so yours don't count, and Crow never reads or copies them. The bundle's runner starts an `opencode serve` of its own there, without your OpenCode config, and asks which providers it is connected to (15 s limit, beside Codex's check and like it after the host check). `state` is `signed_in` (a sign-in is stored there), `environment` (none is, but a provider's key is in the environment) or `signed_out`; null with a `problem` when it couldn't be asked. `providers` has each one's name, its `source` (`stored` or `environment`) and the environment `variable`'s name, never a key. `sign_in_command` is what to run in a terminal to sign in. Signed out is a warning, not a problem: a workspace with a gateway, or a provider whose key is in your OpenCode config, needs no sign-in. Without either, and with no model chosen, OpenCode would run a session on a free model it hosts. Crow sends nothing there: each message fails, and says how to sign in or choose a model.
- **`grok_account`** is whether Grok Build is signed in (crow#2042), asked only of a Grok Build in `harnesses`, else null. The bundle's runner starts a `grok agent stdio`, reads the names of the ways to sign in that it lists, and ends it (35 s limit, beside the other two checks). `state` is `signed_in`, `environment` (no stored sign-in, but an API key) or `signed_out`; null with a `problem` when it couldn't be asked. Never a token, a key or an account's name. Signed out is a warning, not a problem: a workspace with a gateway, or a model in your Grok config with its own key, needs no sign-in.
- **`antigravity_account`** is whether Antigravity is signed in (crow#2044), asked only of an Antigravity in `harnesses`, else null. The bundle's runner runs `agy login --status` and reads its exit code (25 s limit, beside the other checks). `state` is `signed_in` or `signed_out`; null with a `problem` when it couldn't be asked. Never a token or an account's name. Signed out is a warning, not a problem: an API key of your own needs no sign-in.
- `crowd` checks at startup (off the startup path; it never blocks or fails it) and again when `config.json` changes, then answers from that cache. It logs one line per distinct result: "Agent SDK runtime ready: …" or "WARNING: Agent SDK runtime not ready: …". A Codex it can start gets a line of its own for its sign-in, once the probe answers: `Codex sign-in: signed in (chatgpt).`, or a `WARNING:` line that says to run `codex login`. So does an OpenCode it can start: `Crow's OpenCode sign-in: signed in (2 providers).`, or a `WARNING:` line with the command to run. And so do a Grok Build and an Antigravity it can start: `Grok Build sign-in: signed in.`, `Antigravity sign-in: signed in.`

### `crow agents auth-status`

Which Claude account Agent SDK sessions run as, and whether each is signed in ([#1616](https://github.com/corveil/crow/issues/1616)). Read-only.

```bash
crow agents auth-status
crow agents auth-status | jq '.accounts[] | {account, signed_in, method, label}'
crow agents auth-status --refresh | jq '.accounts[] | select(.signed_in | not) | .name'
```

| Flag        | Required | Description                                                  |
| ----------- | -------- | ------------------------------------------------------------ |
| `--refresh` | no       | Check again now instead of answering from the cache          |

```json
{
  "accounts": [
    {
      "account": "default",
      "name": "Default",
      "default": true,
      "workspaces": ["Acme"],
      "signed_in": true,
      "method": "subscription",
      "label": "Claude Max Subscription",
      "email": "op@example.com",
      "organization": "Example",
      "subscription_type": "max",
      "token_source": "claude.ai",
      "api_key_source": null,
      "api_provider": "firstParty",
      "usage": {
        "rate_limits_available": true,
        "rate_limits": { "five_hour": { "utilization": 42, "resets_at": "2026-12-08T22:00:00Z" } }
      },
      "signing_in": false,
      "problem": null
    }
  ],
  "claude_found": true,
  "checked_at": "2026-12-08T19:30:00Z"
}
```

Notes:

- **An account is one Claude config dir.** `default` is the login shell's `CLAUDE_CONFIG_DIR`, or `~/.claude`. Each distinct `CLAUDE_CONFIG_DIR` that a workspace sets in its `sessionEnv` is one more account (`dir-…`, an opaque id), keyed by its real path, so two workspaces naming the same dir share a row. Rows are named after their workspaces, never paths. An SDK work session in such a workspace runs with that `CLAUDE_CONFIG_DIR`; `HOME` is never changed. A Manager always runs as the default account, even one tagged with the workspace, because `sessionEnv` never reaches a Manager's terminal either.
- **`signed_in`** is `claude auth status --json` reporting `loggedIn: true` (exit 0), or the account the Agent SDK reports reading as signed in (a provider other than `firstParty`, such as Bedrock, always does).
- **`method` and `label`**, first match wins: `bedrock` ("Amazon Bedrock"); `custom_endpoint` ("Gateway (<host>)", when every workspace on the account has a Crow gateway); `api_key` ("Claude API Key"); `subscription` ("Claude Max Subscription", "Claude Pro Subscription", …); else `null`. A login-shell `ANTHROPIC_BASE_URL` doesn't count: like a terminal launch, Crow removes it (and `ANTHROPIC_CUSTOM_HEADERS`) from every `claude` it starts, and only a Crow gateway sets them again, for its sessions.
- **`usage`** is the plan's rate-limit windows when Claude Code reports them, else `null` ("Usage unavailable"). API keys, Bedrock and gateways have none.
- `email`, `organization` and the source fields come from the Agent SDK runtime's probe (`node agent-runtime.mjs --probe`), which starts Claude Code without sending a prompt, persisting a session, or running hooks, tools or MCP servers. With no runtime they are `null`.
- **Crow never reads a credential.** It runs `claude auth status` and the probe, and reads only `env.CLAUDE_CODE_ENTRYPOINT` from Claude's settings. Every `claude` crowd starts gets `CLAUDE_CODE_ENTRYPOINT=crow` unless those settings set it.
- Answers are cached for a minute, and dropped after a sign-in or sign-out, when `config.json` changes, and when the `claude` binary is replaced. `--refresh` rechecks (accounts in parallel; up to a minute).
- **Signing in and out** has no `crow` verb: run Claude Code's own `claude auth login` / `claude auth logout` (with the account's `CLAUDE_CONFIG_DIR`), or use Settings → Integrations → **Claude Code**, which runs those same commands for you, from the desktop or a phone. Over RPC: `claude-auth-login-start {account, method: claudeai|console|sso, callback: server|client}` → `{flow_id, url, accepts_code}`, `claude-auth-login-code {flow_id, code}`, `claude-auth-login-cancel {flow_id}`, `claude-auth-logout {account}`; each flow end pushes a `claude-auth-changed` notification.
- Settings → Experimental shows the same result in its **Agent SDK host check** group; **Recheck** is `--refresh`.

### `crow agent-events`

An SDK session's runtime events, read from `crowd`'s event store by cursor ([#1620](https://github.com/corveil/crow/issues/1620)). Read-only. Prints `get-agent-events`.

```bash
crow agent-events --session 3f2a9c1e-7b4d-4e8a-9f61-2c5d8e0b7a14
crow agent-events --session 3f2a9c1e-7b4d-4e8a-9f61-2c5d8e0b7a14 --after 120 --limit 50 | jq '.events[] | {session_seq, type}'
crow agent-events --session 3f2a9c1e-7b4d-4e8a-9f61-2c5d8e0b7a14 --after 120 | jq '{high_water, has_more, snapshot_required}'
```

| Flag        | Required | Description                                                   |
| ----------- | -------- | ------------------------------------------------------------- |
| `--session` | yes      | Session UUID                                                  |
| `--after`   | no       | Print events after this `session_seq` (default 0)             |
| `--limit`   | no       | Print at most this many events, 1 to 1000 (default 100)       |

```json
{
  "session_id": "3F2A9C1E-7B4D-4E8A-9F61-2C5D8E0B7A14",
  "events": [
    {
      "v": 1,
      "session_id": "3F2A9C1E-7B4D-4E8A-9F61-2C5D8E0B7A14",
      "runner_seq": 58,
      "seq": 9312,
      "session_seq": 121,
      "at": "2026-12-08T19:30:00.000Z",
      "type": "turn.started",
      "payload": { "turn_id": "t-7", "status": "running" }
    }
  ],
  "high_water": 121,
  "pruned_through": 0,
  "snapshot_required": false,
  "has_more": false
}
```

Notes:

- **Oldest first**, those whose `session_seq` is above `--after`, up to `--limit` and about 1 MiB. `high_water` is the session's newest `session_seq`; `has_more` says more follow. To read on, pass the last event's `session_seq` as `--after`.
- **Pruned cursors.** The store keeps a day of events, and at least each session's newest 2,000. A cursor older than `pruned_through` gets `snapshot_required: true` and no events; read on from `pruned_through`, or take the session's current state from the `get-agent-snapshot` RPC.
- Only sessions that run, or ran, on the SDK runtime have events; any other session is refused.
- **Browsers follow the same stream live** over the `/rpc` WebSocket: `agent-events-subscribe {session_id, after_session_seq?}` answers `{mode: "replay"|"snapshot", high_water, events | snapshot}`, then pushes `agent-event` and `agent-text-delta` frames until `agent-events-unsubscribe` or the socket closes, or an `agent-events-reset {session_id, reason}` asks the client to subscribe again. Those two methods have no `crow` verb, because the stream belongs to one WebSocket connection; over the Unix socket or `POST /rpc` they return an error naming `get-agent-events`.
- **`get-agent-snapshot {session_id, thread_id?, before_ordinal?, limit?}`** returns the session's status row, its open requests and one thread's newest items, kept under 1 MiB, with `has_more_before` and the `before_ordinal` to page older items from. `thread_id` is `main` (the default), the main conversation, or a subagent's thread, named by the item id of the task tool call that launched it; the answer's `thread_id` names the thread it paged. Each thread pages on its own, so a subagent's items never push the main conversation's first prompts out of its page. The snapshot `agent-events-subscribe` answers with is the main thread's newest page, with `thread_id: "main"`; the SDK view pages back from it as you scroll up, and opens a subagent's thread on that thread's own newest page.

  ```json
  {"jsonrpc": "2.0", "id": 7, "method": "get-agent-snapshot",
   "params": {"session_id": "3F2A9C1E-7B4D-4E8A-9F61-2C5D8E0B7A14", "thread_id": "item:claude:toolu_01Study1", "before_ordinal": 412}}
  ```

  Without `before_ordinal`, a page of the main thread also returns `task_list`: the main conversation's current task list (its most recently updated `todo_list` row), whether or not its item is in the page, so a reader rebuilds the Tasks panel without paging. Without `before_ordinal`, a page of any thread also returns `request_items`: each open request's tool call and the calls above it up to the main conversation, the ones the page doesn't hold, as page rows (`{item, ordinal, …}`). A request about a change to several files (Codex's, one `file_change` call per file, the later ones named `<first file's item id>#<n>`) also returns every file's call, so its approval shows each file it covers. A subagent's request asks about a call in its own thread, never in the main thread's page; with them the SDK view's approval bar shows the command and the subagent that asks, and the subagent's row reads Waiting, before that thread is loaded. They get up to a quarter of the frame: a request's own call first, then its change's other files, then the calls above it. `request_items_left_out` lists the ids of the ones that didn't fit and that the page doesn't hold either, so a reader says a change's file list is incomplete (the SDK view and the Inbox: "2 more files of this change aren't shown") instead of showing fewer files as if they were all. crowd reads at most 256 files of one change for a request: `request_file_counts` gives a larger change's file count by its first call's id (`{"<item id>": 300}`), so a reader counts the files it can't show; it is `{}` otherwise. Every page also returns `tasks`: the session's live tasks, and the ended ones that an item in the page launched or a turn in the page woke on, each as its latest `task.updated` payload (an ended one without `summary` or `usage`, which its call's output already holds). The SDK view links a background task to its call with them, and labels the turn a task's end woke. Without `before_ordinal`, a page also returns `usage_total`, `{tokens}`: each turn's `total_input_tokens` plus `output_tokens`, summed over every turn of the session, not just the page's. The SDK view's header shows the session's tokens from it, whatever page is loaded; an older page's is `null`.
- **An item larger than one 1 MiB frame** (a tool call near the 1 MiB input cap) can't go out live: its subscriber gets a `too_large` reset, and the snapshot that follows leaves it out (`has_more_before`): when it is the main thread's newest item, the page is empty, with a `before_ordinal` just past it. `get-agent-snapshot` with that `before_ordinal` returns it on its own. The SDK view keeps the pages it had loaded and fetches that item, and any page under it it is missing, at once. A tool call's structured `result` never causes this: it gets only the room its input and output text leave below 896 KiB, and is cut, or left out with `result_truncated`, to fit.

---

## Corveil CLI Commands

Settings → General → Corveil CLI's two buttons, as verbs (CROW-1011). Both act on `defaults.binaries["corveil"]` — the path that section stores — and both are **local-only** on `/rpc`: they execute an absolute path on the daemon host, which is the same capability writing that field is gated for. That is no obstacle from the CLI, which reaches the daemon over its 0600 Unix socket and is local by construction.

Pass `--path` to act on a different binary. That is how you check one *before* committing it to config; omit the flag and the configured path is used.

### `crow corveil verify`

Run `corveil --version` and report what came back.

```bash
crow corveil verify
crow corveil verify --path /opt/homebrew/bin/corveil
```

```json
{"ok": true, "message": "corveil 1.4.0", "path": "/opt/homebrew/bin/corveil"}
```

- **Branch on `ok`, not on the exit code.** A corveil that is missing, not executable, exits non-zero, or hangs past 5s is a successful *report* of a broken binary — `ok` is `false` and `message` carries the diagnostic. A non-zero exit from `crow` itself means the request never ran (no daemon, no path configured anywhere).
- `message` is one line. A chatty `--version` banner is truncated to its first, and a binary that writes its version to stderr is still read.
- The 5s ceiling matches the launch-time `corveil skill install` budget, so a wedged binary reports the same way from either.

### `crow corveil reinstall-skill`

Reinstall **every** embedded slash command from the corveil binary — the same `corveil skill install` the daemon runs at launch, without restarting it. The set is enumerated from the binary (`corveil skill list`), so a corveil that ships a new embedded skill gets it installed without a Crow change.

```bash
crow corveil reinstall-skill
crow corveil reinstall-skill --path ~/src/corveil/bin/corveil
```

```json
{
  "ok": true,
  "message": "Skills reinstalled",
  "path": "/opt/homebrew/bin/corveil",
  "skill_path": "/Users/you/Dev/.claude/commands"
}
```

- Each skill lands as `{devRoot}/.claude/commands/<name>.md`; `skill_path` names that directory. The install is idempotent, so running it repeatedly is safe.
- The loop this serves is "I just rebuilt corveil locally; install its new embedded skills." Each skill installs independently — one that fails doesn't abort the rest, and `message` names the ones that didn't install (`ok` is then `false`).
- A run also updates the launch-time corveil warning: succeeding clears it, a per-skill failure replaces it. There is one answer to "is corveil broken?", not a startup one and a button one.

### The Corveil connection

`connect` / `status` / `disconnect` / `orgs` manage the **Corveil OAuth connection** — the source of truth an Integrations → Corveil setup writes, from which the AI gateway and log-shipping configs are generated (CROW-1120). This is the local-only **write path** the browser Connect flow (corveil/crow#1119) and org provisioning (corveil/crow#1121) persist through; it never travels via `set-config`, because the block holds OAuth tokens.

All four are **local-only** on `/rpc`, like the gateway and web-password verbs: `connect` stores tokens and `disconnect` clears them, and the two reads are gated alongside the writes so the whole connection is one local-only surface. From the CLI that is no obstacle — the Unix socket is local by construction.

#### `crow corveil connect`

Store or update the connection. Every field is optional; a blank or omitted one keeps whatever is already stored, so a token refresh can update just the access token and its expiry without restating the refresh token — the same blank-keeps-the-secret contract [`crow gateway set`](#crow-gateway-get--set--clear) has. The merged connection must end up with at least a client id and an access token; `orgKeys` (provisioned separately) are preserved.

```bash
crow corveil connect --base-url https://corveil.example.com --client-id crow-client-1 \
  --access-token "$AT" --refresh-token "$RT" --access-token-expires-at 2026-01-01T00:00:00Z
# A refresh restates only what changed:
crow corveil connect --access-token "$AT" --access-token-expires-at 2027-06-01T12:00:00Z
```

- Options: `--base-url`, `--client-id`, `--user-id`, `--user-email`, `--user-name`, `--access-token`, `--refresh-token`, `--registration-access-token`, `--access-token-expires-at` (ISO-8601).
- Tokens passed on the command line are visible to local `ps` and shell history; the browser Connect flow is the primary writer. The response is the same non-secret payload as `crow corveil status`, plus `"saved": true`.

#### `crow corveil status`

Report the connection state — no secret. Whether a connection exists, its base URL, client id, connected user, org count, access-token expiry, and presence booleans for the tokens. It never prints a token value, so the output is safe to paste into a ticket.

Since CROW-1125 it also reports token health. A background refresher renews the access token before it expires; `state` is the derived health — one of `connected`, `expired` (past expiry, refresh not keeping up), `revoked` (a refresh was rejected with `invalid_grant`/`invalid_client` — the grant is dead), or `disconnected` — and `needs_reconnect` is the "the user must Reconnect" flag (true for `expired` and `revoked`). `last_refresh_at` / `last_refresh_error` expose the refresher's most recent outcome. This is the same signal the Integrations tab keys its Reconnect affordance off.

```bash
crow corveil status
```

```json
{"connected": true, "state": "connected", "needs_reconnect": false,
 "base_url": "https://corveil.example.com", "client_id": "crow-client-1",
 "connected_user": {"id": "u1", "email": "dev@example.com", "name": "Dev"},
 "org_count": 2, "has_access_token": true, "has_refresh_token": true,
 "has_registration_access_token": true, "access_token_expires_at": "2026-01-01T00:00:00Z",
 "last_refresh_at": "2025-12-31T23:00:00Z", "last_refresh_error": null}
```

A disconnected or revoked connection is the cue to reconnect (rerun the browser Connect flow); the refresher recovers an `expired` one on its own once it can reach Corveil again.

#### `crow corveil disconnect`

Clear the stored connection so gateway resolution and the log collector stop using it. Revoking the per-org gateway keys on the Corveil side is a separate step (corveil/crow#1121); this removes the local record.

```bash
crow corveil disconnect
```

- Returns `{"saved": true, "was_connected": <bool>}`. Safe to run when nothing is connected — `was_connected` is then `false`.

#### `crow corveil orgs`

List the per-org gateway-key metadata — org id and name, key id, display prefix, and mint time — never the key material itself (the `sk-citadel-…` value is stored as a per-org secret and copied into the generated gateway header). This is the LOCAL record of what has been provisioned; use `crow corveil list-orgs` to see every org you could select. Empty until an org is provisioned with `crow corveil select-org` (corveil/crow#1121).

```bash
crow corveil orgs
```

```json
{"orgs": [{"org_id": "org1", "org_name": "Acme", "key_id": "key1",
           "key_prefix": "sk-citadel-AbC", "created_at": "2026-01-01T00:00:00Z"}],
 "count": 1}
```

### Org listing + one-key-per-org provisioning (CROW-1121)

Using the connection's OAuth bearer, list the orgs you belong to and provision exactly one gateway key per org. All three are local-only — they act with a credential over the Unix socket and are refused for remote web clients. The `sk-citadel-…` key value is stored as a per-org secret in `corveilConnection`; only its metadata is ever printed.

#### `crow corveil list-orgs`

List the Corveil orgs you belong to (`GET /api/me/organizations`), served through a short-lived cache. Each row carries whether that org already has a provisioned key, so the picker can mark selections without a second call. Pass `--refresh` to bypass the cache and re-fetch.

```bash
crow corveil list-orgs
crow corveil list-orgs --refresh
```

```json
{"orgs": [{"org_id": "org1", "org_name": "Acme", "role": "admin",
           "is_active": true, "provisioned": true}],
 "count": 1}
```

#### `crow corveil select-org`

Mint or reuse the one gateway key for an org. An org that already has a stored key is returned untouched (`"reused": true`) — no new key — so every workspace bound to the org shares it; the backend rotates the key on each mint, so re-minting would break bound gateways. Pass `--rotate` to force a fresh key (the old one is revoked). The org name is taken from `--name` when given, else looked up from your memberships.

```bash
crow corveil select-org --org org1
crow corveil select-org --org org1 --name "Acme" --rotate
```

```json
{"saved": true, "reused": false,
 "org": {"org_id": "org1", "org_name": "Acme", "key_id": "key1",
         "key_prefix": "sk-citadel-AbC", "created_at": "2026-01-01T00:00:00Z"}}
```

#### `crow corveil deselect-org`

Revoke an org's gateway key on the Corveil side (`DELETE /api/keys/{id}`) and drop its local metadata and stored secret. Idempotent — deselecting an org with no key returns `"removed": false`.

```bash
crow corveil deselect-org --org org1
```

- Returns `{"saved": true, "removed": <bool>}`. A revoke that finds the key already gone (404) still succeeds — the end state is "no key".

#### `crow corveil detect-gateways`

Detect **manual** `x-citadel-api-key` gateways — the legacy way to reach Corveil before the first-class connection — and classify each against the stored connection (CROW-1126). It scans the Manager gateway and every workspace gateway; gateways without the header (a non-Corveil proxy) are ignored, and key material is never printed (only a redacted prefix).

```bash
crow corveil detect-gateways
```

```json
{"gateways": [
   {"target": "workspace", "target_name": "Acme", "base_url": "https://gw.corveil.example",
    "value_kind": "plaintext", "key_prefix": "sk-citadel-Ab…", "classification": "linkable"},
   {"target": "manager", "target_name": "Manager", "base_url": "https://gw.corveil.example",
    "value_kind": "plaintext", "key_prefix": "sk-citadel-Cd…", "classification": "managed",
    "org_id": "org1", "org_name": "Acme"}],
 "count": 2, "connected": true}
```

- **`classification`** is one of:
  - **`managed`** — the gateway already equals the connection's derived gateway for a provisioned org (`org_id`/`org_name` name it). Nothing to migrate.
  - **`linkable`** — a plaintext key on the connection's base URL. Adopt it with `crow corveil link-gateway` below.
  - **`manual`** — not linkable yet; a `reason` field says why (no connection, an `op://` value, or a base URL that doesn't match the connection).

#### `crow corveil link-gateway`

Adopt a detected gateway's existing plaintext key into the connection as a named org's key (CROW-1126) — the connection now owns it and the org shows as provisioned. Non-disruptive (the running key is unchanged) and offline: the Corveil backend has no key→org lookup, so you name the `--org`. Pass exactly one of `--workspace <name|uuid>` (resolved like `crow gateway` — a UUID or a unique name, error on unknown/ambiguous) or `--manager`.

```bash
crow corveil link-gateway --workspace Acme --org org1
crow corveil link-gateway --manager --org org1 --org-name "Acme"
```

```json
{"saved": true, "linked": true, "target": "workspace", "target_name": "Acme",
 "org": {"org_id": "org1", "org_name": "Acme", "key_prefix": "sk-citadel-Ab…",
         "created_at": "2026-01-01T00:00:00Z"}}
```

- The adopted key is stored with **no key id** (it was minted by hand, not by this client). That is also the upgrade path: a later `crow corveil select-org --org org1` sees the empty id, skips the reuse fast-path, and mints a real managed key.
- Only a gateway on the **connection's own base URL** is adopted — `derivedGateway` would otherwise pair the key with the wrong host (trailing slashes are ignored). `op://` references are not adopted (only plaintext keys), and a target with no manual gateway is refused.
- If the org already has a **provisioned** key, `link-gateway` refuses rather than silently dropping its revoke handle. Retire it first with `crow corveil deselect-org --org org1` (which revokes it on Corveil), then link — or just `select-org` to mint a fresh managed key.

---

### This machine (`crow machine`)

Each install of Crow has a stable machine id (crow#1821), minted once into `machine.json` in Application Support and checked against a hash of this machine's hardware UUID on every start, so a copied folder gets a new id. While the `machines.identity` trial flag is on, crowd registers the machine with each Corveil destination of the workspaces that upload session logs (a heartbeat every 30 s), and every session-log upload carries `machine_id`. See [the session-log collector](session-log-collector.md#machine-identity-and-heartbeat-crow1821).

#### `crow machine show`

```bash
crow machine show
crow machine show | jq '.destinations[] | {base_url, last_ok_at, last_error, paused}'
```

```json
{"machine_id": "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F",
 "label": "Mac-mini", "label_source": "host_name",
 "always_on": true, "always_on_source": "battery",
 "flag": {"key": "machines.identity", "on": true},
 "interval_seconds": 30,
 "destinations": [
   {"base_url": "https://corveil.example", "workspaces": ["RadiusMethod"],
    "last_ok_at": "2026-12-20T15:42:00Z", "last_attempt_at": "2026-12-20T15:42:00Z",
    "last_error": null, "consecutive_failures": 0,
    "next_attempt_at": "2026-12-20T15:42:30Z", "paused": null}],
 "fleet": {
   "flag": {"key": "machines.fleet", "on": true},
   "debounce_seconds": 15, "keep_alive_seconds": 300,
   "destinations": [
     {"base_url": "https://corveil.example", "workspaces": ["RadiusMethod"],
      "last_ok_at": "2026-12-20T15:41:52Z", "last_attempt_at": "2026-12-20T15:41:52Z",
      "last_error": null, "consecutive_failures": 0, "next_attempt_at": null,
      "paused": null, "sessions_sent": 4, "content_dropped": false}]}}
```

- `destinations` is empty while `machines.identity` is off: crowd sends nothing then.
- `always_on` is what the heartbeat tells Corveil about whether this machine stays up: true for a machine with no battery (`always_on_source: battery`), unless [`crow machine set --always-on`](#crow-machine-set) overrides it (`custom`).
- `paused` is `feature_disabled` when Corveil's machine registry is off for the key's organization, or `conflict` when another member already registered this id. A paused destination waits until the flag or its own workspaces' config changes, or crowd restarts; a `feature_disabled` one is also checked once an hour (`next_attempt_at`), so it resumes on its own when the organization turns the registry on.
- Failures back off from 60 s to 15 minutes; `consecutive_failures` and `next_attempt_at` show where it stands. No key is ever printed.
- `fleet` is the live-state push (crow#1825, the `machines.fleet` trial flag): one row per destination, with how many sessions the last accepted snapshot carried and whether its content fields had to be dropped to fit. Its `destinations` are empty while the flag is off.

#### `crow machine fleet-preview`

While the `machines.fleet` trial flag is on (it needs `machines.identity` on too), crowd sends each Corveil destination a snapshot of its own workspaces' live sessions within 15 s of a change, and every 5 minutes anyway: activity, stuck reasons, ticket and PR, and, scrubbed, what each one waits on. `fleet-preview` prints exactly the body the next push to one destination would send, and sends nothing. It works with the flag off, so you can read what would go before turning it on. Local-only. Every field is listed in [the session-log collector](session-log-collector.md#live-state-crow1825).

```bash
crow machine fleet-preview                                   # the only destination
crow machine fleet-preview --workspace RadiusMethod          # the destination that workspace uploads to
crow machine fleet-preview --destination https://corveil.example | jq '.sessions[] | {name, activity, stuck_reasons}'
```

```json
{"sessions": [
   {"session_uid": "1A2B3C4D-5E6F-4A7B-8C9D-0E1F2A3B4C5D", "name": "crow-1825-live-state-push",
    "kind": "work", "status": "active", "agent_kind": "claude-code",
    "activity": "waiting_input", "stuck_reasons": ["waiting_on_input"],
    "repo": "corveil/crow", "workspace": "RadiusMethod",
    "last_activity_at": "2026-12-20T15:41:40Z",
    "pending_request": {"kind": "user_input", "title": "Which base branch?",
                        "options": [{"label": "main", "recommended": true}, {"label": "release", "recommended": false}]}}],
 "pages": [],
 "reviews": []}
```

- stdout is the body alone; stderr says which destination it is for, its size, and whether content fields were dropped to fit Corveil's caps (300 sessions, 256 KB) or the flag is off.
- With several destinations, pick one with `--destination <base URL>` or `--workspace <name>`; otherwise it fails and lists them.

#### `crow machine doctor`

Says why this machine can't take work before you send it some, with what fixes each problem. Run it on the machine that should do the work. It changes nothing and logs nothing, and it never prints a key. Local-only.

```bash
crow machine doctor                                          # the workspaces dispatch is on for
crow machine doctor --workspace Acme                         # only what concerns this one
crow machine doctor 2>/dev/null | jq -r '.checks[] | select(.status != "ok") | .fix'
```

```json
{"ok": false, "failures": 1, "warnings": 1, "checks": [
   {"check": "build", "status": "ok", "subject": null, "fix": null,
    "text": "crowd 0.3.0+b09e2f4, up to date with main"},
   {"check": "heartbeat", "status": "fail", "subject": "https://corveil.example (Acme)",
    "text": "Corveil's crow_machines switch (the machine registry) is off for this org",
    "fix": "Have a Corveil admin turn crow_machines on for the org. crowd checks again within the hour, or at once when it restarts"},
   {"check": "clone", "status": "warn", "subject": "Acme: acme/api",
    "text": "it isn't cloned in the workspace's folder, so work for it is refused",
    "fix": "gh repo clone acme/api /Users/jane/Dev/Acme/api"}]}
```

The JSON is on stdout; each problem and its fix are also on stderr, one under the other. It exits 1 when a check failed.

| `check` | What it looks at |
|---|---|
| `build` | Whether crowd is behind `main`, by the last comparison (`crow version check` makes a new one) |
| `heartbeat` | `machines.identity`, and each Corveil gateway's last heartbeat |
| `dispatch` | `machines.dispatch` and this machine's opt-in (`crow machine dispatch enable`) |
| `key` | Whether the key dispatch uses for each gateway can be read, `op://` included, and its Corveil accepts it and says whose it is. That is the [machine key](dispatch.md#the-key-it-uses) where one is set, which must also belong to the gateway's org. If nobody has said which org that is, the fix is the [`confirm-org`](#crow-gateway-machine-key-confirm-org) command to run |
| `agent` | Whether the agents for the work this machine takes were installed when crowd started |
| `sdk_runtime` | Whether it stops any work this machine takes (`--kinds`): a task without a ticket needs it on for work sessions, and a kind that is set to run on it needs it to start Claude Code. Other agents go back to a terminal, so they aren't stopped |
| `workspace` | The folder, the gateway, session-log upload, and a tracked repo or Jira project |
| `clone` | Whether an issue for each repo the workspace names (always-include and auto-review) opens in a clone here, by the rule `start-work` uses: a fork in the repo's folder, or a clone outside the dev root, doesn't count. Also where its Jira tickets open, clones no workspace tracks, and repos that open in another workspace. A pattern such as `acme/*` names no one repo, so it isn't checked |
| `tailscale` | Whether `tailscale serve` gives this Crow an HTTPS address on your tailnet, and a web password lets another machine in. An address counts by the same rule as in [`crow machines peers`](tailnet.md), so one under a name the machine no longer has doesn't. When port 443 already serves something else, the fix uses another port. Your other Crows look only on 443, so with `machines.tailnet` on, another port is a warning |

- `fail`: no work starts here, or none for that workspace or gateway. `warn`: some work is refused, or your other machines can't open this Crow.
- Without `--workspace` it checks the workspaces dispatch is on for, with their gateways' keys and heartbeats, or those that upload session logs when dispatch was never set up. Another workspace's locked key isn't a finding.
- Corveil doesn't tell a machine whether its `crow_dispatch` switch is on for the org. `crow dispatch` says so when you send.

#### `crow machine label`

Name the machine in Corveil. It defaults to the short host name, and the next heartbeat carries the new name. Local-only.

```bash
crow machine label "Mac mini (reviews)"
crow machine label --clear        # back to the host name
```

- At most 200 bytes, no control characters. Returns the same JSON as `crow machine show`.

#### `crow machine set`

Say whether this machine stays up (crow#1832). The heartbeat tells Corveil `always_on`, and the [machine picker](dispatch.md#picking-the-machine) prefers a machine that stays up over one that doesn't, whatever their load. By default a machine with no battery stays up; `--always-on` overrides that, and `auto` goes back to it. Local-only.

```bash
crow machine set --always-on false      # a desktop that sleeps at night
crow machine set --always-on true       # a laptop that lives on its dock
crow machine set --always-on auto       # back to the battery rule
```

- Kept in `machine.json` with the label. Returns the same JSON as `crow machine show`; the next heartbeat carries the new value.

#### `crow machine dispatch`

Whether this machine takes sessions your other machines send through Corveil (crow#1824), behind the `machines.dispatch` trial flag. Off by default; `enable` and `disable` are local-only. See [Dispatch](dispatch.md).

```bash
crow machine dispatch enable --workspaces Acme,Corveil --kinds work,review,manager \
  --max-concurrent 2 --per-hour 6            # --agents codex,claude-code  --require-approval
crow machine dispatch show | jq '{enabled, active, idle_reason, pending_approvals, recent}'
crow machine dispatch approve 0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10
crow machine dispatch decline 0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10
crow machine dispatch disable                # keeps the lists for the next enable
```

```json
{"machine_id": "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F", "label": "Mac-mini",
 "flag": {"key": "machines.dispatch", "on": true}, "identity_flag_on": true,
 "enabled": true,
 "settings": {"enabled": true, "workspaces": ["Acme"], "kinds": ["work", "review"], "agents": [],
              "max_concurrent": 2, "per_hour": 6, "require_approval": false, "updated_at": "2026-12-21T10:00:00Z"},
 "active": true, "idle_reason": null,
 "destinations": [{"base_url": "https://corveil.example", "workspaces": ["Acme"], "last_poll_at": "…",
                   "last_ok_at": "…", "next_poll_at": "…", "last_error": null, "paused": null}],
 "pending_approvals": [{"run_id": "0b5c6a52-…", "requested_by": "user_123", "source": "decision",
                        "workspace": "Acme", "mode": "work", "url": "https://github.com/acme/widgets/issues/42"}],
 "in_flight": [], "recent": [{"run_id": "…", "state": "completed", "session_id": "…"}]}
```

- `enable` takes allowlists: a run for another workspace, mode or agent is refused. A flag left out keeps its value; a workspace must exist on this machine. With a flag off, `enable` saves the settings and answers with a `warning` naming the flag to turn on.
- `--max-concurrent` and `--per-hour` hold for each Corveil gateway (each org) on its own, so one org's runs never hold back or refuse another org's.
- `idle_reason` says why nothing is polled: a flag off, or dispatch not enabled.
- `approve` claims a waiting run and starts it; `decline` fails it with "declined by the operator". The Inbox's Dispatch card does the same.

### Your machines and dispatch (`crow machines`, `crow dispatch`)

#### `crow machines list`

```bash
crow machines list | jq '.machines[] | {label, machine_uid, online, workspaces, dispatch, this_machine}'
crow machines list --workspace Acme --mode manager | jq '{auto, machines: [.machines[] | {label, cpu, free_memory, weight, score, skip_text}]}'
crow machines list --sessions | jq '.machines[] | {label, sessions: [.sessions[]? | {name, activity}]}'
```

- Asks each Corveil destination for your registered machines. `dispatch` is null when Corveil doesn't report it. A destination that fails is listed in `errors`.
- With the `machines.picker` trial flag on (crow#1832), each row also has the picker's inputs: `cores`, `cpu` (the one-minute average, 0–1), `free_memory` (available over total), `memory_total_bytes`, `sampled_at`, `weight` and `weight_value`, and `always_on`. Then its `score`, or `skip` and `skip_text` with the reason Automatic passes it over (`offline`, `workspace_missing`, `agent_missing`, `dispatch_off`, `needs_prompt`, `prompt_too_long`, `refused_here` (this machine's own dispatch policy would refuse the run: `refusal` says why; the listing checks only the agent, `crow dispatch` the whole run), `busy`, `low_memory`, `manual_only`, `no_sample`, `stale_sample`, `future_sample`, `dispatch_unconfirmed`: the first that applies, in this order), `pickable`: whether you can still pick it by hand, and `dispatch_confirmed`: `false` when Corveil doesn't report the machine's dispatch opt-in. This machine is always listed, scored from its own sample taken now, even when no gateway knows it (`registered: false`).
- `dispatch_unconfirmed`: Corveil doesn't report another machine's dispatch opt-in, and a machine that isn't opted in never polls, so a run pinned to it would wait unclaimed until it expires. Automatic never picks such a machine; you can pick it by hand. One that also sends no fresh load sample shows the sample's reason as its `skip`, with `dispatch_confirmed: false`. A machine whose heartbeat's dispatch block reaches here is checked against it instead (`dispatch_off`).
- A sample's age is counted from the earlier of its `sampled_at` and Corveil's `last_seen_at`, so a machine whose clock runs ahead isn't skipped as `future_sample`.
- `--workspace` asks only that workspace's gateway and scores each machine for a session there: `--agent` and `--mode` narrow it, and `auto` is the machine Automatic would pick now (`null`, with `auto_error`, when none fits). `--mode manager` scores this machine as a Manager started here; `work`, `explore` and `review` score it as `crow dispatch` does, through its own opt-in, so `auto` is what `crow dispatch --host auto` picks, and `auto_routing: "corveil"` (with `auto: null`) says it would leave the run to Corveil's routing. `best_unconfirmed` names the machine that would have ranked first but was passed over because its opt-in is unknown, with its `skip` and `sampled`. `sampled: false` means it sends no fresh load sample, so it can't be scored and might rank first: it is named unless the best machine that can take the session stays up and it doesn't. The RPC also takes `has_prompt` and `prompt_bytes` (New sends them): without a first message another machine can't take a Manager (`needs_prompt`), and over 16 KB it can't take one at all (`prompt_too_long`). The flags are ignored while the trial is off.
- `--sessions` adds to each machine the live sessions Corveil has for it, as the [Machines page](machines-map.md) shows them: `id`, `name`, `kind`, `status`, `agent_kind`, `activity`, `activity_since`, `stuck_reasons`, `repo`, `workspace`, `ticket_url`, `pr_url`, `last_seen_at` and `stale`, never what was said in them. They are read only while the `machines.fleet` and `machines.identity` trial flags are on here (`sessions_flag.on` says so; without them no row has `sessions`). An empty list means that none was reported, not that none runs: a machine that doesn't send its sessions looks the same. `sessions` is null, and `sessions_errors` says why, when a gateway couldn't say, or its workspace uses a [machine key](dispatch.md#the-key-it-uses), which Corveil doesn't let read sessions. It doesn't go with `--workspace`.

```json
{"machines": [
   {"label": "MacBook", "machine_uid": "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F", "this_machine": true, "online": true,
    "cores": 12, "cpu": 0.62, "free_memory": 0.21, "weight": "normal", "weight_value": 50, "always_on": false,
    "score": 23.87, "skip": null, "skip_text": null, "pickable": true},
   {"label": "Mac mini", "machine_uid": "BBBB0000-0000-4000-8000-0000000000B1", "this_machine": false, "online": true,
    "cores": 10, "cpu": 0.08, "free_memory": 0.64, "weight": "prefer", "weight_value": 100, "always_on": true,
    "score": 588.8, "skip": null, "skip_text": null, "pickable": true}],
 "errors": [],
 "auto": {"machine_uid": "BBBB0000-0000-4000-8000-0000000000B1", "label": "Mac mini", "this_machine": false, "automatic": true},
 "flag": {"key": "machines.picker", "on": true}}
```

#### `crow machines peers`

List your other Crows, found on your tailnet, behind the `machines.tailnet` trial flag. It needs no Corveil. Each machine needs the flag on, and `tailscale serve` in front of its Crow. Every field and reason is in [Your other Crows on Tailscale](tailnet.md#the-list).

```bash
crow machines peers | jq '.peers[] | {label, web_url, reachable, path}'
crow machines peers --refresh | jq '.others[] | {node, reason, error}'   # ask every machine now
crow machines peers | jq '.this_machine | {web_url, hint}'               # can the others find this one?
```

- `peers` are the Crows found, each machine id once. One that went away stays with `reachable: false` until crowd restarts.
- `others` are your machines that aren't in `peers`, with the reason: `offline`, `not_asked`, `no_answer`, `not_crow`, `duplicate_machine_id` or `this_machine_id`.
- With the flag off, nothing is asked and both lists are empty.

#### `crow machines weight`

How much this machine's picker likes sending work to a machine (crow#1832): `prefer` (100), `normal` (50, the default), `less` (25) or `manual` (0: Automatic never picks it, but you still can by name). A machine's score is weight × cores × (1 − CPU) × free memory. A run that [`crow dispatch --host auto`](#crow-dispatch) leaves to Corveil's routing, because the best machine's opt-in is unknown, isn't scored: the first opted-in machine to poll takes it, whatever its weight or load. The weights are this crowd's own, kept in `machine.json`, so each of your machines can weigh the others its own way. Settings → Integrations → Machines sets the same weights.

```bash
crow machines weight "Mac mini" prefer
crow machines weight this less               # this machine, for its own picks
crow machines weight BBBB0000-0000-4000-8000-0000000000B1 manual
```

- `<machine>` is a machine id, a label (looked up among your registered machines, in any case), or `this`. A label two machines share is refused: pass the id.
- Prints `{machine_uid, label, weight, weight_value, weights}`; `weights` is every weight set, by machine id. Setting `normal` removes the entry.

#### `crow machines picks`

Sum the pick log: how often each machine was picked over the last `--days` (default 7, up to 365). crowd logs every pick to `{devRoot}/.claude/machine-picks.jsonl`: `crow create-manager --host` and `crow spawn-child --host`, New's Host, and `crow dispatch` while `machines.picker` is on. Each line has when, manual or automatic, the machine chosen, and every candidate's score or skip reason.

```bash
crow machines picks
crow machines picks --days 30 | jq '.machines[] | {label, picks, share}'
```

```json
{"days": 7, "since": "2026-12-15T09:00:00Z", "total": 24, "landed": 23,
 "automatic": 19, "manual": 5, "no_fit": 1, "corveil_routed": 0, "failed": 0, "others_unasked": 0,
 "machines": [
   {"machine_uid": "BBBB0000-0000-4000-8000-0000000000B1", "label": "Mac mini", "this_machine": false,
    "picks": 17, "automatic": 15, "manual": 2, "share": 0.739},
   {"machine_uid": "6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F", "label": "MacBook", "this_machine": true,
    "picks": 6, "automatic": 4, "manual": 2, "share": 0.261}],
 "log": "/Users/me/Dev/.claude/machine-picks.jsonl"}
```

- `landed` counts picks that settled on a machine and didn't fail; `share` is each machine's part of them. `no_fit` counts picks no machine could take (or, by hand, not the machine named), and `failed` those whose start or send failed, including a run left to Corveil's routing. `corveil_routed` counts `crow dispatch --host auto` runs that no machine was confirmed for, left to Corveil's routing. `others_unasked` counts picks made among this machine alone because the workspace's gateway couldn't be asked (a key that didn't resolve, a timeout); each such log entry carries the reason, so read the shares against it.
- Only picks are logged: a Manager started without a host (`crow create-manager` without `--host`) isn't one.

#### `crow dispatch`

Queue a session for one of your machines in Corveil, then wait for it to start. Local-only: it spends the workspace gateway's Corveil key.

```bash
crow dispatch --host "Mac mini" --workspace Acme --url https://github.com/acme/widgets/issues/42
crow dispatch --host auto --workspace Acme --url https://github.com/acme/widgets/pull/7 --no-wait
crow dispatch --host 6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F --workspace Acme --mode manager \
  --prompt "Find out why the nightly build is slow" --agent codex
crow dispatch --workspace Acme --url https://github.com/acme/widgets/issues/43 --autonomy hold
crow dispatch --workspace Acme --repo acme/widgets --prompt "Make the upload test deterministic"
```

- `--host` is a machine id, a label from `crow machines list`, or `auto` (any of your machines with the workspace). An id or label is looked up on the workspace's gateway, in any case, and sent as Corveil registered it. With the `machines.picker` trial flag on, `auto` is the picker's choice (the least-loaded machine that can take the run, as [`crow machines list --workspace --mode work`](#crow-machines-list) scores them), the run is pinned to it, and the reply's `host` names it. A machine whose dispatch opt-in Corveil doesn't report is never pinned. When such a machine would rank first, the run isn't pinned to the next best either (that would take it away from `auto`): it is left to Corveil's routing as with the trial off, so the first opted-in machine to poll takes it, this one included. The same goes for such a machine that sends no fresh load sample (`machines.picker` off there, or an older Crow): it can't be scored, so it might rank first, and the run is left to Corveil unless the best machine that can take it stays up and that one doesn't. When none fits but such a machine might, the run is left to Corveil too, not refused. The reply then has `routing: "corveil"`, `best_unconfirmed` and a `warning` naming the machine passed over. This machine is pinned only when its own dispatch policy would take the run as sent (`refused_here` otherwise). When none fits, the error says why each machine was skipped, and nothing is sent. Every send is logged as a pick. `--mode` defaults from the URL (`/pull/` → review, else work); `--prompt` with `--repo` is ticketless work (the receiving machine needs the SDK runtime on for work sessions), and `--prompt` alone a manager run.
- `--workspace` must be configured on this machine: the run goes only through that workspace's own Corveil gateway. A workspace whose gateway can't be used here (no session-log upload, or an `op://` key that didn't resolve) is refused with the reason, and nothing is sent.
- `--autonomy` is `ship`, `ask` or `hold` ([the merge setting](#the-merge-setting-crow-merge-gate-crow-set-autonomy-crow-mark-wip)), for work and explore runs only. Ship and Hold travel as `full-send` and `full-stop`, which a machine on an older Crow also knows; one that doesn't know `ask` refuses the run. A setting the machine couldn't put in force comes back as `final.output.autonomy_error`, and as a `warning`.
- A session whose agent didn't start, or a Manager that opened without its prompt, comes back as `final.output.start_warning`, and as a `warning`: the session exists but nothing is working on it yet. `crow machine dispatch show` on the receiving machine has the reason in that run's `start_warning`.
- Prints Corveil's answer (`run_id`, `status`, `target`, `required_caps`, `expires_at`, `base_url`), then waits up to `--wait-seconds` (900), asking only the gateway at `base_url`, and adds `final`, the run as `crow dispatch-status` shows it. A run that fails exits 1. A warning from that wait (still waiting, or what a completed run's session didn't get) is added after the send's own `warning`, such as why the run wasn't pinned, not in its place.
- Only the workspace's own key is read: another gateway's slow or locked `op://` key never holds a send up.

#### `crow dispatch-status`

```bash
crow dispatch-status 0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10 | jq '{status, output, error}'
```

- `output` carries `session_id`, `machine_uid` and `session_name` once the machine started it; `error` says why it didn't (a refusal names its check).
- Every Corveil gateway is asked at once, each reading its own key; the first that knows the run answers, so a silent gateway or a locked `op://` key elsewhere doesn't hold it up.

## Automation Commands

Settings → Automation: which sessions launch in auto permission mode, whether Crow watches for `crow:auto` / `crow:explore` / `crow:merge` labels, and whether it responds to changes-requested reviews and failed checks on your behalf.

The tab also renders three board-filter lists (excluded review repos, ignored review labels, excluded ticket repos). Those are `AppConfig.defaults` fields and are written by [`crow defaults set`](#crow-defaults-get--set) — one writer, one set of list semantics. `crow automation get` echoes them read-only so the tab still reads as a whole from one call.

Same patch contract as the settings verbs above — only the flags you pass change, and passing none is an error rather than a silent no-op. Booleans take an explicit `true`/`false`, which matters more here than anywhere else: **seven of these toggles default to on**, so a bare-flag design could never turn one off.

### `crow automation get | set`

```bash
crow automation get

crow automation set --auto-merge-watcher-enabled true
crow automation set --respond-to-failed-checks true --auto-rebase-and-resolve-conflicts true
crow automation set --manager-auto-permission-mode false && crow restart-manager
```

**Permission modes** — each passes `--permission-mode auto` to the agent at launch. `--jobs-auto-permission-mode` is here rather than under `crow job` so all five read and write as one group, even though the web UI renders it on the Jobs tab. On Claude Code 2.1.257–2.1.338 auto mode could stall once on the first extra-workdir Read (CROW-1176; removed in 2.1.339, #1673); Crow does not bypass such prompts. `--permission-prompts none` is print-mode only and is not wired (CROW-1215).

| Flag                                 | Default | Description                                                          |
| ------------------------------------ | ------- | -------------------------------------------------------------------- |
| `--remote-control-enabled`           | `false` | Launch new Claude Code sessions with `--rc` (drivable from claude.ai) |
| `--manager-auto-permission-mode`     | `true`  | Manager terminal runs `crow`/`gh`/`git` without per-call approval     |
| `--review-auto-permission-mode`      | `true`  | Code-review sessions run their review flow unattended                 |
| `--coder-view-auto-permission-mode`  | `false` | New work coder views start in auto-accept instead of plan mode        |
| `--jobs-auto-permission-mode`        | `true`  | Scheduled jobs run unattended                                         |

**Attribution & watchers**

| Flag                            | Default | Description                                                              |
| ------------------------------- | ------- | ------------------------------------------------------------------------ |
| `--attribution-trailers`        | `true`  | Write a per-worktree hook adding a `Crow-Session: <uuid>` commit trailer  |
| `--attribution-model`           | `true`  | Name the model in Crow footers printed by [`crow attribution`](#crow-attribution) |
| `--auto-create-watcher-enabled` | `false` | Auto-launch a workspace for issues assigned to you labeled `crow:auto` or `crow:explore` |
| `--auto-merge-watcher-enabled`  | `false` | Merge PRs set to Ship once the merge gate passes                          |
| `--review-in-progress-label`    | `false` | Set a `crow/reviewing` status on PRs while a Crow review is in progress   |

**Auto-respond** — Crow acts on a PR's behalf without you asking: three of these type an instruction into the session's agent terminal, one calls the host API directly.

| Flag                                   | Default | Description                                                       |
| -------------------------------------- | ------- | ----------------------------------------------------------------- |
| `--respond-to-changes-requested`       | `true`  | Respond to a changes-requested review                             |
| `--respond-to-failed-checks`           | `false` | Respond to failed CI checks                                       |
| `--auto-rebase-and-resolve-conflicts`  | `false` | Bring behind or conflicting PRs up to date with the base (per `--pr-update-strategy`) and hand conflicts to the agent. [Some PRs that are only behind are left alone](automation.md#prs-auto-rebase-leaves-alone-crow1972) |
| `--auto-re-request-review`             | `true`  | Re-request review once a changes-requested PR's fix has landed, or when only a stale approval holds a PR set to Ship |
| `--pr-update-strategy`                 | `rebase` | How behind or conflicting PRs are updated: `rebase` or `merge` (see below) |
| `--modernize-after-days`               | `7`     | PRs this many days behind their base's newer commits go to `/crow-catch-up` instead of being updated; `0` turns it off (0–365, see below) |

**PR update strategy** (CROW-1544) — how auto-rebase updates a behind or conflicting PR, and what the conflict prompt tells the agent to do. A workspace can override it with [`crow workspace edit --pr-update-strategy`](#workspace-field-flags).

- **`rebase`** (the default, and the only behaviour before this setting): rebase onto `origin/<base>` and push with `--force-with-lease`. A conflicting rebase is aborted and handed to the agent, which is asked to rebase, resolve and force-push while the PR has no reviews, and to merge the base in and push normally once it has one, so the commits a reviewer read stay on the branch. It tries the rebase first, and pushes nothing if the conflict is gone. Once the base was merged into a branch this way, auto-rebase merges it again on later updates and pushes without force, because a rebase would drop the merge and bring the resolved conflict back.
- **`merge`**: never rewrite the branch's history, for teams that don't allow a reviewed branch to be force-pushed. A PR GitHub reports as BEHIND with no conflicts (`MERGEABLE`) is updated with `gh pr update-branch`, which adds a merge commit server-side, and the agent gets no prompt. Any other PR gets `git merge origin/<base>` in its worktree and a plain `git push`. If that merge conflicts, Crow runs `git merge --abort`, leaves the tree clean, and asks the agent to merge the base in, resolve, run the tests and push normally, and not to rebase or force-push. GitLab MRs take the local-merge path (no `mr rebase` suggestion).

```bash
crow automation set --pr-update-strategy merge
```

**Modernize old PRs** (crow#1811) — a clean rebase doesn't prove an old PR still belongs. While `--auto-rebase-and-resolve-conflicts` is on, a Crow PR that has gone more than `--modernize-after-days` days without its base's newer commits (counted from the oldest base commit it lacks) isn't rebased or merged. Crow asks the session's agent, once per PR head, to run `/crow-catch-up <pr-url> --strategy <strategy>`. The skill reports **MODERNIZE** (update the branch the way the strategy says), **REWORK** (explain the smallest rewrite and push nothing) or **CLOSE** (cite the evidence and close nothing). A new head resumes normal auto-rebase. `0` turns the check off. See [Automation](automation.md#old-prs-go-to-crow-catch-up-crow1811).

```bash
crow automation set --modernize-after-days 14
```

**Context compaction** (CROW-1493) — Crow types `/compact` into a large, idle Claude Code session before its prompt cache expires, so a later resume writes a small cache instead of rebuilding a large one. Compaction keeps a summary, not the conversation, so the agent loses detail. See [Context size and compaction](context-compaction.md).

| Flag                                 | Default  | Description                                                          |
| ------------------------------------ | -------- | -------------------------------------------------------------------- |
| `--auto-compact`                     | `false`  | Compact idle, large sessions while their cache is still warm          |
| `--auto-compact-min-context-tokens`  | `200000` | Context size that counts as large (10000–10000000)                    |
| `--auto-compact-idle-minutes`        | `50`     | Minutes since the last model call before compacting (1–1440)          |

```bash
crow automation set --auto-compact true --auto-compact-idle-minutes 45
```

**Auto kick-off** (#1608) — lets [`/crow-backlog-brief`](automation.md#auto-kick-off) label `crow:auto` on tickets that pass its written litmus, so the `crow:auto` watcher starts them. It needs `--auto-create-watcher-enabled true` to start anything. Every other ticket still goes to the operator as a card.

| Flag                          | Default | Description                                                          |
| ----------------------------- | ------- | -------------------------------------------------------------------- |
| `--auto-kickoff-enabled`      | `false` | Let the brief label tickets that pass its litmus                      |
| `--auto-kickoff-daily-limit`  | `3`     | The most tickets in any 24 hours, across every brief (1–25)           |

```bash
crow automation set --auto-kickoff-enabled true --auto-kickoff-daily-limit 3
```

At least one flag from any group is required.

Returns:

```json
{
  "automation": {
    "remote_control_enabled": false,
    "manager_auto_permission_mode": true,
    "review_auto_permission_mode": true,
    "coder_view_auto_permission_mode": false,
    "jobs_auto_permission_mode": true,
    "attribution_trailers": true,
    "attribution_model": true,
    "auto_create_watcher_enabled": false,
    "auto_merge_watcher_enabled": true,
    "auto_respond": {
      "respond_to_changes_requested": true,
      "respond_to_failed_checks": false,
      "auto_rebase_and_resolve_conflicts": false,
      "auto_re_request_review": true,
      "pr_update_strategy": "rebase",
      "modernize_after_days": 7
    },
    "context_compaction": {
      "auto_compact": false,
      "min_context_tokens": 200000,
      "idle_minutes": 50
    },
    "auto_kickoff": {
      "enabled": false,
      "daily_limit": 3
    },
    "defaults": {
      "exclude_review_repos": ["corveil/*"],
      "ignore_review_labels": [],
      "exclude_ticket_repos": [],
      "effective_exclude_review_repos": ["corveil/*", "acme/legacy"]
    },
    "config_readable": true
  },
  "restart_required": false,
  "manager_restart_required": false
}
```

Notes:

- **Nothing here needs a `crowd` restart.** The daemon re-reads `config.json` rather than holding a snapshot, so `restart_required` is always `false` and every change is live within about one board poll (~60s). The permission modes and `--remote-control-enabled` apply to **newly launched** sessions and `--attribution-trailers` to **newly created** worktrees; running sessions and existing worktrees are untouched.
- **`--manager-auto-permission-mode` is the one exception.** It is baked into the Manager terminal's stored shell command, so it only takes effect on a Manager rebuild. Changing it returns `"manager_restart_required": true` (plus a warning on stderr) — run [`crow restart-manager`](#crow-restart-manager) to apply it.
- **The whole `defaults` block in the response is read-only here.** Write those three lists with [`crow defaults set`](#crow-defaults-get--set); `automation-set` ignores `add_*` / `remove_*` / `clear_*` params even if a hand-rolled RPC call sends them.
- **`defaults.effective_exclude_review_repos` is additionally derived** — the global exclude list unioned with every workspace's own `excludeReviewRepos`, which is what the review board actually filters on. It is the only way to see the per-workspace half from the CLI, and explains why `crow defaults set --clear-exclude-review-repos` may not unhide a repo.
- **`config_readable: false`** means `config.json` exists but could not be decoded: the values shown are defaults, not what is on disk. A `set` against such a file is refused rather than overwriting it.
- **`--attribution-model`** takes effect on the next [`crow attribution`](#crow-attribution) call; footers already posted keep what they say.


### `crow ci-queue status | set | hold | release | order | let-run | ack | relabel | leave | stop | start`

The experimental CI queue controller (crow#1787), Settings → Experimental → CI queue. While on, `crowd` serializes the label-gated `ci:full` suite across session PRs: per repo that follows the CI Gate convention, one queued PR (the holder) carries `ci:full`; the others are stripped, and when the holder merges the next ready PR is updated from its base and labeled. No agent turn is involved. The full policy is in [`docs/ci-queue-controller.md`](ci-queue-controller.md).

```bash
crow ci-queue set --enabled true                    # turn it on (off by default)
crow ci-queue status --repo corveil/corveil         # holder, order, not-ready reasons, open decisions
crow ci-queue order --repo corveil/corveil --pr 5012   # run #5012 next
crow ci-queue hold --repo corveil/corveil --pr 5003    # never label #5003; strip it if it has ci:full
crow ci-queue release --repo corveil/corveil --pr 5003
crow ci-queue let-run --repo corveil/corveil --pr 5020 # I labeled it by hand: leave it outside the queue
crow ci-queue ack --repo corveil/corveil --pr 5001     # the holder's fix is coming: keep waiting
crow ci-queue relabel --repo corveil/corveil --pr 5001 # someone removed ci:full from the holder: put it back
crow ci-queue leave --repo corveil/corveil --pr 5030   # set the PR to Hold
crow ci-queue stop --repo corveil/corveil              # no more queue writes in that repo
crow ci-queue start --repo corveil/corveil
```

The decisions only you can make arrive as `ciQueueDecision` notifications, with their buttons on the Merge train page, and each button is one of these verbs (`status` lists them under `decisions[].actions[].cli`). Turning it off with `crow ci-queue set --enabled false` stops every queue write at once and leaves each PR as it is.

### `crow merge-train status | compare | set`

The merge train (crow#1978, crow#1983): one train per repo does every branch update, `ci:full` and merge of its Ship PRs, in the repos where `set` lets it act. Elsewhere it at most plans, while the `merge.trainShadow` trial is on. `status` and `compare` only read. The states, the outcomes and how each number is counted are in [`docs/merge-train.md`](merge-train.md).

```bash
crow merge-train set --repo acme/api --acting true  # it updates, labels and merges there, and nothing else in crowd does
crow merge-train set --repo acme/api --acting false # back to at most planning; the auto-merge watcher takes over
crow flag on merge.trainShadow --days 14            # plan in the repos where it doesn't act (off by default)
crow merge-train status --repo acme/api             # each PR's place, state, next step and why it waits
crow merge-train status | jq '.repos[].cars[] | select(.state == "needs_you") | {number, stop, reasons}'
crow merge-train compare --repo acme/api --days 7   # the plan beside what happened, per PR (1 to 14 days)
crow merge-train compare | jq '.repos[] | {repo, planned, happened}'
```

`set` takes effect at once and prints `{"merge_train": {"repo", "acting", "acting_repos"}, "restart_required": false}`. `status` gives `acting_repos`, and per repo `acting`, `cars` in the order the train takes them, `turn` (the PR being updated or tested), what `merged` in the last 24 hours, and the last 20 `log` rows. `compare` gives `planned` and `happened` with the suites per merged PR, `planned.merges_refused` for merges the gate stopped right before, and each PR's `outcome`. A number with nothing to count is `null`.

### `crow flag list | on | off | clear | verdict`

Trial flags (crow#1810), Settings → Experimental → Trials. Each new behavior that might not stay ships behind a flag defined in Crow's code, with an owner, the metric the trial reports against, and a scope (`global`, or `perSession`). Turning one on starts a one-week trial. When it ends, its owner records **keep** (leave it on) or **kill** (turn it off); either verdict means a follow-up that deletes the flag. Past its expiry with no verdict the flag stays on, and shows as `needs_verdict` here, in Settings and on the control room. The lifecycle and how to add a flag are in [`docs/trial-flags.md`](trial-flags.md).

```bash
crow flag list                                   # every registered flag: owner, metric, state, dates, days left, verdict
crow flag on ci.fullChip                         # start a 7-day trial
crow flag on ci.fullChip --days 3                # 1 to 30 days
crow flag off <key> --session 6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11   # this session only (perSession flags)
crow flag clear <key> --session 6B1C1F6E-1C2B-4E54-9C61-0D7A0E4F1A11 # back to the global state
crow flag verdict ci.fullChip kill --note "Nobody looked at it"
crow flag off ci.fullChip                        # off, and the trial ends without a verdict
```

Notes:

- **`state`** is `off`, `on`, `needs_verdict`, `kept` or `killed`. `started_at` and `expires_at` are ISO 8601 UTC, and null while off. `days_left` is whole days to expiry, rounded up, and 0 once past. `waiting` is true for `needs_verdict`, and for a trial within 2 days of expiry.
- **Order of resolution:** a killed flag is off everywhere. Otherwise a `perSession` flag's session override wins, then the global state. A `global` flag has no session override, and `--session` on one is refused.
- **`crow flag on`** on a flag that already ran starts a new trial, with a new `started_at` and no verdict. **`crow flag off`** ends the trial; to end it with a record, give the verdict first. Either way a verdict the replaced trial had moves to `earlier_verdicts` (oldest first, the last 20), so the control room still records it in Corveil even when the flag changed before its next run. Earlier verdicts never change whether the flag is on.
- **`--by`** defaults to the connected Corveil user's name, else this machine's user, so the control room can link the Decision to their Person.
- An unknown key is refused with the list of known keys. A Settings save never writes the `experiments` block.

### `crow web-diag tail`

The web UI's diagnostic log (crow#1801). Every open web UI page sends `crowd` a snapshot about every 60 s and an event for each WebGL context loss, visibility change, `pagehide` / `pageshow`, `online` / `offline` and `/rpc` connect or drop. `crowd` appends them to `~/.local/share/crow/web-diag.jsonl` (2 MiB, one rotated generation in `web-diag.jsonl.1`). It exists for a browser with no inspector attached, such as an iPad: when the operator says "it just happened", read what led up to it.

```bash
crow web-diag tail                                  # the newest 200 events, oldest first, plus one row per page load
crow web-diag tail --since 15m                      # what crowd received in the last 15 minutes
crow web-diag tail --type webgl_context_lost        # each canvas's first context loss, with snapshots of that moment and the minute before
crow web-diag tail --client lq3x9a2b --since 2h --limit 1000   # one page load (an id prefix works)
```

Each event has `type`, `client_id` (one page load), `ua`, `ts` (the browser's clock), `t` (ms since that page loaded) and `received_at` (`crowd`'s clock, which `--since` filters on). A `snapshot` carries `dom`, `chat_log`, `agent_log`, `sidebar_rows`, `animations` (`document.getAnimations()`), `animations_running` (those not paused) and `resting` (motion is stopped because nobody is using the window: unfocused, hidden, or 30 s without input), `canvases`, `brand_marks` (the particle marks still drawing), the sidebar rebuilds and chat pages, resets and events since the last snapshot, `stalls` and `stall_max_ms` (times the main thread was blocked for more than about 250 ms, checked only while someone is using the window) and `stall_watch_ms` (how much of the interval that was: with 0, `stalls` says nothing), `memory` (Chromium only) and `view` (`session_id`, `kind`, `sidebar_open`), plus `context_losses` (the page's total) and `context_losses_by_host` (per canvas, keyed `source host`: `lost`, `restored` and `storm` since load; null before any loss). A `webgl_context_lost` names its `source` (`brand` with the mark's `host`, or `xterm`), the `visibility`, a `snapshot` and `before` (the last periodic snapshot, or null). It is logged once per canvas: a canvas that keeps losing its context can't push other events out of the log (crow#1845). Later losses and restores are only counted, a `webgl_context_restored` is logged for the first restore only, and a canvas that loses its context 20 times within a second logs one `webgl_context_storm` (`losses`, `restores`, `window_losses`, `window_ms`). A `ws` event is the page's `/rpc` connection opening or dropping; a drop carries its close `code`, which is 4000 when the page gave up on a link that answered nothing. No prompts, transcript text or keys are logged.
### `crow attribution`

Print the finished Crow footer line for a review or an authored artifact, naming the model as well as the harness (CROW-1533). Skills call this when they post, then paste its output verbatim at the end of the body.

```bash
crow attribution --kind review
# [🐦‍⬛ Reviewed by Crow via Claude Code · claude-opus-5-5](https://github.com/corveil/crow)

crow attribution --kind created --session <uuid>
# [🐦‍⬛ Created with Crow via OpenAI Codex · gpt-5.5-codex](https://github.com/corveil/crow)

crow attribution --kind review --no-model
# [🐦‍⬛ Reviewed by Crow via Claude Code](https://github.com/corveil/crow)
```

| Flag | Default | Description |
| --- | --- | --- |
| `--kind review\|created` | required | `review` for PR reviews; `created` for issues, PR descriptions and other artifacts Crow wrote |
| `--session <uuid>` | `$CROW_SESSION_ID` | Whose harness and model to name |
| `--no-model` | off | Leave the model out of this one footer |

Notes:

- **Prints plain text, not JSON**, like `crow version`: the line goes straight into a body.
- **The model is read when you run it**, from the session's `context.model` (see [`crow get-session`](#crow-get-session)). It isn't baked into the skill at install time like the agent name, because it can change mid-session (`/model`, Codex config). Claude Code and Codex sessions report a model; other harnesses don't yet.
- **The model is left out**, and the footer still printed with exit status 0, when `attributionModel` is `false` (`crow automation set --attribution-model false`, or Settings → Automation), when `--no-model` is passed, when the session is unset, unknown or malformed, when the daemon can't be reached or the setting can't be read, when the harness reports no model, or when the model id fails validation.
- **The model id is untrusted.** It comes from the API response, which a third-party gateway controls. It is printed only if it matches `^[A-Za-z0-9._-]{1,64}$`, which rules out shell metacharacters, Markdown or HTML, and ARNs or deployment paths that would leak an account id, region or internal name.
- **The harness name comes from the session's `agent_kind`**, so `--session` names that session's harness. Without a session it falls back to `$CROW_AGENT_DISPLAY_NAME` / `$CROW_AGENT_KIND`. The verb never reads gateway headers or the session's gateway fields.
- **The footer is informational.** No CI check, merge rule or approval keys off it.

---

## Worktree Commands

### `crow add-worktree`

Register a git worktree for a session. The app uses `--repo-path` to run git commands against the main repo when needed.

```bash
crow add-worktree \
  --session <uuid> \
  --repo "acme-api" \
  --repo-path "/Users/you/Dev/Corveil/acme-api" \
  --path "/Users/you/Dev/Corveil/acme-api-123-feature" \
  --branch "feature/acme-api-123" \
  --primary
```

| Flag          | Required | Description                                                                |
| ------------- | -------- | -------------------------------------------------------------------------- |
| `--session`   | yes      | Session UUID                                                               |
| `--repo`      | yes      | Repo name                                                                  |
| `--path`      | yes      | Worktree path                                                              |
| `--branch`    | yes      | Branch name                                                                |
| `--repo-path` | no       | Main repo path (used when shelling out to git against the primary repo)    |
| `--primary`   | no       | Flag — mark this as the primary worktree for the session. The **first** worktree of a session is primary even without this flag (CROW-1218). |

> Note: `add-worktree` does **not** support a `--workspace` flag. Workspace association is derived from `--path`: its first folder under the dev root is the workspace.
>
> `--path` must be exactly `{devRoot}/{workspace}/{dir}`, where `{workspace}` is a configured workspace (case-insensitive), or `{devRoot}/crow-reviews/{dir}` for review clones (CROW-1396). Symlinks and `..` are resolved first, and the path as written must name that same folder — `{devRoot}/alias/x` where `alias` is a symlink to a workspace folder is refused, because Crow reads the workspace from the stored string. Anything else — directly in the dev root, nested deeper, an unconfigured folder, outside the dev root — is rejected with `invalid_params` before git runs or a row is stored; the error names the configured workspaces and the fix (`crow workspace add`). Worktrees registered before this check are left alone.
>
> When the repo tracks `.claude/settings.local.json` (CROW-1785), `add-worktree` sets git's `skip-worktree` bit on it in the new worktree, for work and job sessions, so Crow's per-session writes there can't block auto-rebase or be committed, and the result carries a `warning` that says how to stop tracking the file:
>
> ```json
> {"worktree_id":"…","session_id":"…","path":"…","primary":true,"warning":"This repo tracks .claude/settings.local.json, …"}
> ```

### `crow list-worktrees`

```bash
crow list-worktrees --session <uuid>
```

---

## Terminal Commands

### `crow new-terminal`

Create a new terminal tab inside a session. Use `--managed` for the primary Claude Code terminal that Crow auto-starts and tracks readiness for.

```bash
crow new-terminal --session <uuid> --cwd "/path/to/worktree" --name "Claude Code" --command "claude" --managed
```

| Flag        | Required | Description                                                              |
| ----------- | -------- | ------------------------------------------------------------------------ |
| `--session` | yes      | Session UUID                                                             |
| `--cwd`     | yes      | Working directory                                                        |
| `--name`    | no       | Terminal display name                                                    |
| `--command` | no       | Command to run once the shell is ready                                   |
| `--managed` | no       | Flag — mark as a managed Claude Code terminal (readiness tracking, auto-launch) |

`--managed` is refused for a session on the SDK runtime: its agent runs in the SDK runner (`crow start-agent`), and a terminal agent would run a second one on the same conversation. A Shell tab (no `--managed`) is fine. `crow set-runtime --session <uuid> terminal` moves the session to a terminal.

### `crow list-terminals`

```bash
crow list-terminals --session <uuid>
```

### `crow close-terminal`

Close a terminal tab in a session.

```bash
crow close-terminal --session <uuid> --terminal <uuid>
```

### `crow recreate-terminal`

Rebuild a terminal whose tmux window has degraded scrollback (CROW-804). Kills the stale window, creates a fresh correctly-configured one at the same worktree, and relaunches the session's agent with `--continue` so the conversation carries over.

```bash
crow recreate-terminal --session <uuid> --terminal <uuid>
```

### `crow relaunch-agent`

Open a managed terminal for a session that no longer has one — its tmux window was pruned, so selecting it left the previous session's pane on screen (CROW-1295). Resumes the agent the way a recovered terminal does (`--continue` / `resume`), rather than re-pasting the original first-launch command. Refuses a Manager session, a session that already has a managed terminal, and a session on the SDK runtime, whose agent runs in the SDK runner: start it with `crow start-agent`, or move it to a terminal with `crow set-runtime --session <uuid> terminal` (crow#1624).

```bash
crow relaunch-agent --session <uuid>
```

| Flag         | Required | Description   |
| ------------ | -------- | ------------- |
| `--session`  | yes      | Session UUID  |
| `--terminal` | yes      | Terminal UUID |

**Destructive to whatever is running in that pane** — anything mid-flight dies with the window. The web UI asks for confirmation first; from the CLI that judgement is yours.

### `crow rename-terminal`

Rename a terminal tab. The new name is positional.

```bash
crow rename-terminal --session <uuid> --terminal <uuid> "Build watcher"
```

| Arg / Flag              | Required | Description       |
| ----------------------- | -------- | ----------------- |
| `--session`             | yes      | Session UUID      |
| `--terminal`            | yes      | Terminal UUID     |
| *(positional)* `NAME`   | yes      | New terminal name |

Returns `{"session_id": "...", "terminal_id": "...", "name": "..."}`.

### `crow send`

Write text to a terminal. Newlines in `TEXT` are converted to Enter keypresses; include a trailing newline to submit a command. A literal `\n` or `\t` in `TEXT` is turned into a real newline or tab first, so `"yes\n"` submits from any shell.

The text is pasted with tmux's bracketed-paste markers, so an agent TUI (or a shell with bracketed paste on) receives a multi-line `TEXT` as one paste, not line by line; the trailing newline is sent as a separate Enter after it. When the text does not reach the pane (unknown terminal, or tmux fails) the command exits non-zero with an error instead of printing `{"sent": true}`.

The web Chat view uses the same `send` RPC with `raw: true`, which skips the `\n` / `\t` rewrite so pasted code arrives unchanged. The CLI has no flag for it.

```bash
crow send --session <uuid> --terminal <uuid> "claude --continue"$'\n'
```

Without `--terminal` the text goes to the session's agent (crow#1623). A terminal session's is typed into its agent terminal (`agent_terminal_id`). An SDK session's (`agent_runtime: sdk`) goes to its runner as one message: one trailing newline is dropped, inner newlines are kept, and nothing is typed anywhere. By default the message steers the running turn, reaching the agent at its next step; `--queue` puts it in crowd's queue for the session instead ([`crow queue list`](#crow-queue-list)), and crowd sends it as a next turn once the running turn ends. With nothing running and nothing queued, a queued message starts a turn at once. The output adds `route` (`sdk`), `mode` and `command_id`; a queued message also has `queued` (false when it went at once), `queue_id`, `position` and `queue_length`.

```bash
crow send --session <sdk-session-uuid> "Also run the linter before you push."
# → {"command_id": "…", "mode": "steer", "route": "sdk", "sent": true}
crow send --session <sdk-session-uuid> --queue "When you're done, summarise what changed."
```

Run inside a Crow session, `crow send` passes `$CROW_SESSION_ID` as `from_session` (crow#1812). crowd treats that send as the session's (a Manager driving a coder), not the operator's: it goes in the same way, but the target's `attention` record ([`crow get-session`](#crow-get-session)) counts it under `session`, never as a touch. An SDK send's output adds `origin`: `session` for such a send, otherwise `operator`. A `from_session` that isn't a UUID is refused. A queued message keeps its origin until crowd sends it.

```bash
# In a Manager's terminal, CROW_SESSION_ID is the Manager's id:
crow send --session <sdk-session-uuid> "Rebase on main, then push."
# → {"command_id": "…", "mode": "steer", "origin": "session", "route": "sdk", "sent": true}
```

An SDK session whose runner has stopped (a completed session left idle, say) gets a new runner that resumes its conversation, then the text; the session keeps its status. `--queue` starts it the same way unless the session's queue is paused, and `--wait-ready` sends at once instead of waiting for a stopped runner to come up on its own. The send's RPC allows 190 seconds for the start, since Grok Build can be slow to load. It refuses text while its runner is starting or reconnecting, once the session is archived, and while its agent waits on an approval or a question, since the text would not answer it: the error names the open request and points at [`crow approve`](#crow-approve) and [`crow answer-question`](#crow-answer-question). `--terminal` still types into an SDK session's Shell tab, but naming its agent terminal is refused, so a second agent never resumes the same conversation. `--queue` doesn't go with `--terminal`.

`--wait-ready` waits until the session's agent is `idle` (see `agent_state` under [`crow get-session`](#crow-get-session)) before pasting, so the text can't land in a shell or a half-drawn TUI. It fails with an error, and sends nothing, when the agent exits first or `--timeout` passes. `--wait-ack` waits after the paste until the agent picks the text up — `agent_state` moves to `working` (or `waiting_permission`), or `last_prompt_at` changes — and adds `"accepted": true` to the output. On timeout it prints `"accepted": false` and exits non-zero. If the agent was already busy before the send, only a new `last_prompt_at` counts. Both flags need the agent as the target: leave `--terminal` off, or set it to `agent_terminal_id`; on an SDK session leave it off. They read the same `agent_state` and `last_prompt_at` for SDK sessions, where crowd derives `agent_state` from the runtime (#1621). Should a crowd report none for one, the CLI reads its runner instead (`starting` while it connects, `waiting_permission` while it holds a request, else `working` or `idle` by `agent_runner.turn_state`). On an SDK session `--wait-ack` takes the runner's ack of the message as the pick-up and adds `"accepted_by": "runtime"`: the message is in the conversation (steering the turn, or queued for the next), with no composer to sit in, so a busy agent needs no new `last_prompt_at`. `--timeout` applies to each wait separately.

Text for a session's agent terminal is refused when the agent has exited and its pane is back at a shell (`agent_state` `exited`), since the shell would run it as a command and backticks in it are command substitution (CROW-1540). The command exits non-zero with `The agent isn't running: its pane is at a shell. Relaunch it, or pass --allow-shell to type into the shell anyway.` A bare agent launch (`"claude --continue"` above: the agent's binary, its flags, at most a `resume`/`continue` subcommand, optional `export NAME=value &&` prefixes, no other shell syntax) is allowed into a shell. Text that only starts with an agent's name, such as ``claude the failure is in `swift test` ``, is refused like any other prompt. Typed into a pane an agent already owns, launch text goes in as plain text and is not treated as a launch. `--allow-shell` types anything into the shell. Plain Shell tabs aren't checked, and when tmux can't report what the pane runs the text is sent as before.

```bash
crow send --session <uuid> --terminal <agent-terminal-uuid> --allow-shell "git status"$'\n'
```

```bash
crow send --session <uuid> --terminal <agent-terminal-uuid> --wait-ready --wait-ack "Read BRIEF.md and start."$'\n'
# → {"accepted": true, "agent_state": "working", "last_prompt_at": "2026-11-20T15:04:05.120Z", "sent": true}
```

When `--terminal` is the session's agent terminal and its `context` (see [Context size and compaction](context-compaction.md#seeing-it)) is both `large` and `cache_expired`, `crow send` still sends, then prints a warning on stderr naming the token count; stdout stays the same JSON (CROW-1499). It reads `get-session` once before the send for this; if that read fails, the send goes ahead without the check.

```bash
crow send --session <uuid> --terminal <agent-terminal-uuid> "Pick this back up."$'\n'
# stdout → {"sent": true}
# stderr → crow: warning: sent into a cold session: its prompt cache had expired (idle 3h 2m), so this message re-writes all 704,312 tokens of context to the cache. See context in crow get-session.
```

| Arg / Flag              | Required | Description       |
| ----------------------- | -------- | ----------------- |
| `--session`             | yes      | Session UUID      |
| `--terminal`            | no       | Terminal UUID. Omit to send to the session's agent |
| `--queue`               | no       | SDK session: queue the message for a next turn instead of steering this one |
| `--wait-ready`          | no       | Wait until the agent is idle before sending |
| `--wait-ack`            | no       | After sending, wait until the agent picks the text up; report `accepted` |
| `--timeout`             | no       | Seconds each wait may take (default 60, max 3600) |
| `--allow-shell`         | no       | Type into an agent terminal even when its pane is at a shell (the agent exited) |
| *(positional)* `TEXT`   | yes      | Text to send      |

### `crow wait`

Block until a session's agent reaches an `agent_state`, without a sleep loop. The CLI polls `get-session` (every 250ms) and prints the readiness fields once the state matches. It exits non-zero when the agent exits first (unless `--until exited`), when the session has no agent terminal, or when `--timeout` passes.

```bash
crow create-manager --workspace Corveil          # → {"session_id": "<uuid>", ...}
crow wait --session <uuid> --until idle --timeout 120
# → {"agent_state": "idle", "agent_terminal_id": "...", "last_prompt_at": null, "session_id": "...", "waited_seconds": 6.25}
```

| Arg / Flag   | Required | Description |
| ------------ | -------- | ----------- |
| `--session`  | yes      | Session UUID |
| `--until`    | yes      | `starting`, `idle`, `working`, `waiting_permission`, `usage_limited` or `exited` |
| `--timeout`  | no       | Seconds to wait before failing (default 60, max 3600) |

`--until working` can miss a very short turn that starts and ends between two polls. To confirm a prompt arrived, use `crow send --wait-ack`, which also checks `last_prompt_at`.

### `crow answer-question`

Answer the question a session's agent is waiting on (an `AskUserQuestion`) without driving its picker by hand. `--answers` is a JSON array with one object per question, in order: `selected` holds zero-based option indexes (exactly one for a single-select question), `other` is free text.

```bash
crow answer-question --session <uuid> --answers '[{"selected":[1]},{"selected":[0,2],"other":"XL"}]'
# SDK session → {"delivered": "runtime", "request_id": "request:claude:toolu_01…"}
# terminal session → {"delivered": "picker"}
```

With neither `--tool-id` nor `--request` it answers the session's one open question; with several open it errors and lists their ids. On an SDK session the answers go to the runner as data, keyed by question, and no keys are pressed. A question that is no longer live there (the runner restarted, or it was already answered) is refused: tell the agent with `crow send` instead. On a terminal session Crow plans the key presses against the question in the transcript, as `answer_question` over MCP does.

| Arg / Flag   | Required | Description |
| ------------ | -------- | ----------- |
| `--session`  | yes      | Session UUID |
| `--answers`  | yes      | JSON array of `{selected, other}`, one per question |
| `--tool-id`  | no       | The question's tool call id (`pending_question.tool_id`) |
| `--request`  | no       | An SDK session's request id. Not with `--tool-id` |

### `crow approve`

Answer an approval an SDK session's agent is waiting on: a command, file edit or tool it asked to run.

```bash
crow approve --session <uuid> --decision accept
# → {"decision": "accept", "request_id": "request:claude:toolu_01…", "session_id": "<uuid>"}
crow approve --session <uuid> --decision always
# → {"decision": "accept_for_session", "request_id": "request:claude:toolu_01…", "session_id": "<uuid>"}
crow approve --session <uuid> --request request:claude:toolu_01… --decision decline --feedback "Use rg instead of grep -r."
# An MCP server's form (Codex): one --answer per field, again for each choice of a multi-select field
crow approve --session <uuid> --request "request:codex:019b…:call_m#elicitation-1" --decision accept --answer team=Web --answer count=2
# → {"decision": "accept", "request_id": "request:codex:019b…:call_m#elicitation-1", "session_id": "<uuid>"}
```

| Decision  | Effect |
| --------- | ------ |
| `accept`  | Allow this once |
| `always`  | "Always allow this session": allow it, and calls like it, for the rest of the session. It keeps the rule Claude Code suggested for the call, for this session only, and writes no settings file. Refused when the request doesn't offer it (Claude Code suggested nothing, or asked not to offer it). `accept-for-session` is the same decision |
| `decline` | Refuse it and the turn goes on; `--feedback` tells the agent what to do instead |
| `cancel`  | Refuse it and stop the turn |

Without `--request` it answers the session's one open approval and errors, listing the ids, when there are several or none. A question is answered with `crow answer-question`, not here. An MCP server's form (a Codex `mcp_elicitation` request with `questions`, one per field) is filled in here, with `--decision accept` and `--answer <question id>=<answer>`: a choice by its label as `pending_request.questions` lists it (two choices with one title are listed with their values, `Web (id1)`, and a blank choice as `(blank)`) or by its value, anything else as typed, and `--answer` again for another field or another choice of a multi-select field. A field left out gets its default; `--answer <id>=` with nothing after it sends the field empty instead (an empty list for a multi-select field). `get-session` lists a pending form's fields as `pending_request.questions` (each `{id, header, question, multi_select, options, default, required}`, `default` being the answer that sends the field's default, or `null`, and `required` true for a field the form can't send empty) beside its `reason` (the server's message, and any default no answer can send), so a caller reads the ids before answering. A form that needs an answer offers no one-click accept, but accept with its answers is taken; the runner refuses an answer the form can't take ("count: \"2.5\" isn't an integer") or a missing field it needs ("answer count: the form needs it"). crowd refuses `--answer` for a request that has no form, or a question id the form doesn't have. A request that isn't pending, or that the runner no longer holds, is refused. Terminal sessions are refused: their agent asks for approval in its own terminal.

The SDK session view in the web UI answers through the same `approve` RPC, with a fresh `command_id` (a UUID) for each click. crowd and the runner apply a `command_id` once, so a repeat gets the first answer back and changes nothing. The RPC also takes `feedback` as another name for `message`, and a form's answers as `answers`: question id → a string or a list of strings.

| Arg / Flag    | Required | Description |
| ------------- | -------- | ----------- |
| `--session`   | yes      | Session UUID |
| `--decision`  | yes      | `accept`, `always`, `decline` or `cancel` (`accept-for-session` is `always`) |
| `--request`   | no       | The approval's request id |
| `--feedback`  | no       | With `decline` only: what the agent should do instead. `--message` is the same flag |
| `--answer`    | no       | With `accept` only: `<question id>=<answer>` for an MCP server's form, or `<question id>=` to send the field empty. Repeat it for more |

### `crow interrupt`

Stop an SDK session's running turn. The command waits up to 20 seconds, polling `get-session`, for the turn to stop.

```bash
crow interrupt --session <uuid>
# → {"agent_state": "idle", "force": false, "interrupted": true, "outcome": "interrupt_requested", "session_id": "<uuid>", "stopped": true, "turn_state": "interrupted"}
```

It stops the turn only: background commands, Monitors and subagents keep running (#1698), and [`crow stop-agent-task`](#crow-stop-agent-task) stops those. `outcome` is `interrupt_requested`, `idle` (no turn was running; nothing is done and the command exits 0) or `force_stopped`. A turn that hasn't stopped after 20 seconds prints a warning on stderr naming `--force`, and the command exits non-zero. `--force` kills the runner's agent outright and returns at once; the session's agent starts again with the next message. It does so whenever a runner is attached, even when no turn is running, because it is the way out for an agent that is stuck whatever turn state it reports. Terminal sessions are refused.

| Arg / Flag   | Required | Description |
| ------------ | -------- | ----------- |
| `--session`  | yes      | Session UUID |
| `--force`    | no       | Kill the agent instead of asking it to stop |
| `--with-children` | no  | Also stop the running turn of each of the session's live children |

`--with-children` ([crow#1831](https://github.com/corveil/crow/issues/1831)) also stops each live child the session started with [`crow spawn-child`](#crow-spawn-child), as the web's **Stop all** does (a session that only records it as parent is left alone). Each gets a row under `children` with its `outcome`: `interrupt_requested` (or `force_stopped` with `--force`), `idle` for a child with no turn running, which is left alone even with `--force`, `skipped` for a child that runs in a terminal, or `error` with the reason. The command waits for the session's own turn only. Without the flag only the session stops, and the children run on. MCP's `interrupt_session` refuses it: stopping a session's children stays with the operator. A stopped session's [child notices](automation.md#child-notices) wait for its next message, so a notice doesn't start the turn you stopped.

```bash
crow interrupt --session <uuid> --with-children
# → {"outcome": "interrupt_requested", "children": [{"session_id": "…", "name": "api-retry-backoff", "outcome": "interrupt_requested"}, {"session_id": "…", "name": "docs-pass", "outcome": "idle"}], "…": "…"}
```

A Stop or a Force stop also pauses the session's message queue when it has messages: nothing queued starts on its own until you send a message or run [`crow queue send-now`](#crow-queue-send-now). The pause goes on before the stop is sent, so a turn that ends by itself meanwhile doesn't start the next message either; with nothing running (`idle`) the queue is left as it was. An empty queue is never paused. While a stop is in progress, `agent_runner.stop` in `get-session` shows its `phase`: `stopping`, `closing` (the interrupt got no answer in 10 s and the runner is closing the query), `unresponsive` (nothing ended the turn 20 s after the Stop: use `--force`) or `force_stopping`. It is null again once the turn ends.

### `crow stop-agent-task`

Stop one background task of an SDK session (crow#1697), or all of them, without stopping the session: a background command, a Monitor, a subagent or a workflow. The turn, if one runs, goes on, and so does the agent. Name the task by its `task_id`, from `background_tasks` in [`crow get-session`](#crow-get-session) (#1696) or the `task.updated` events in [`crow agent-events`](#crow-agent-events). The command waits for each task to end, about 5 seconds at most.

```bash
crow stop-agent-task --session <uuid> --task bthn8ww4f
# → {"session_id": "<uuid>", "status": "stopped", "stopped": true, "task_id": "bthn8ww4f"}

crow stop-agent-task --session <uuid> --all
# → {"all": true, "session_id": "<uuid>", "stopped": true, "tasks": [{"status": "stopped", "stopped": true, "task_id": "bthn8ww4f"}, {"status": "stopped", "stopped": true, "task_id": "aaf6cdc33dbc01faa"}]}
```

Claude Code stops background commands, Monitors and subagents alike, and stopping a subagent also stops the commands it is running. Stopping a subagent tells the agent it was stopped, which may start a short turn of its own. `--all` stops every running task except housekeeping (`ambient`) ones; with no runner it stops nothing and prints an empty `tasks`. A task that wasn't stopped has `stopped: false` and a `reason`: `not_running` (it ended on its own first; `status` says how), `timeout` (it hadn't ended within the wait; the stop may still land), `unsupported` (Claude Code can't stop this kind of task), `failed` (Claude Code refused; `error` says why) or `unknown_task`. A `--task` the session doesn't run, or one that has ended, is refused. The command exits non-zero when a task may still be running (`timeout`, `unsupported`, `failed`, `unknown_task`). Terminal sessions are refused. It never interrupts the turn: [`crow interrupt`](#crow-interrupt) does that, and `crow interrupt --force` ends everything the agent runs.

| Arg / Flag   | Required | Description |
| ------------ | -------- | ----------- |
| `--session`  | yes      | Session UUID |
| `--task`     | one of   | The task's `task_id` |
| `--all`      | one of   | Every running task that isn't housekeeping |

### `crow queue list`

List the messages queued for an SDK session's next turns (crow#1631), in the order they go. crowd holds the queue, so every browser and the CLI see the same one, and a reload keeps it. When a turn ends normally crowd sends the first message as the next turn. After a Stop, a Force stop or a failed turn a queue with messages is paused and nothing starts on its own; removing its last message lifts the pause.

```bash
crow queue list --session <uuid>
# → {"entries": [{"attachments": [], "id": "<id>", "position": 1, "queued_at": "2026-12-08T10:00:00Z", "text": "Then run the tests."}], "pause_reason": null, "paused": false, "session_id": "<uuid>"}
```

`pause_reason` is `stopped`, `failed`, or why the runtime refused the head. The same queue is `agent_queue` on `get-session` and `list-sessions` rows of SDK sessions. Terminal sessions are refused.

| Arg / Flag   | Required | Description |
| ------------ | -------- | ----------- |
| `--session`  | yes      | Session UUID |

### `crow queue remove`

Take a message out of an SDK session's queue. The web view's "Edit in the composer" does the same and puts the text back in the composer.

```bash
crow queue remove --session <uuid> --id <id>
# → {"entries": [], "entry": {"attachments": [], "id": "<id>", "text": "Then run the tests."}, "pause_reason": null, "paused": false, "removed": true, "session_id": "<uuid>"}
```

Removing a message that is no longer queued (sent or removed already) prints `"removed": false` and exits 0. A message that is being sent at that moment can't be taken back, and is refused.

| Arg / Flag   | Required | Description |
| ------------ | -------- | ----------- |
| `--session`  | yes      | Session UUID |
| `--id`       | yes      | The queued message's id |

### `crow queue send-now`

Send a queued message now: into the running turn as a steer, or as a new turn when none is running. It lifts a pause.

```bash
crow queue send-now --session <uuid>             # the first queued message
crow queue send-now --session <uuid> --id <id>
# → {"entries": [], "mode": "steer", "pause_reason": null, "paused": false, "sent": true, "sent_id": "<id>", "session_id": "<uuid>"}
```

A message that is no longer queued prints `"sent": false` and exits 0. Like `crow send`, it is refused while the agent waits on an approval or a question.

| Arg / Flag   | Required | Description |
| ------------ | -------- | ----------- |
| `--session`  | yes      | Session UUID |
| `--id`       | no       | The queued message's id (default: the first) |

### `crow get-agent-options`

Show the model, effort and permission mode an SDK session runs with, and what each can change to (crow#1631).

```bash
crow get-agent-options --session <uuid>
# → {"auto_per_model": true, "catalog": "live", "context_window": 1000000, "effort": "high", "effort_default": false, "effort_levels": ["low", "medium", "high", "max"], "model": "opus", "model_default": false, "model_display_name": "Opus", "models": [...], "permission_mode": "default", "permission_mode_label": "Supervised", "permission_modes": [{"description": "Ask before commands and file changes.", "label": "Supervised", "value": "default"}, ...], "session_id": "<uuid>"}
```

`models` lists what this session's Claude Code offers, each with its `supported_effort_levels` and `supports_auto_mode` (`catalog: "live"`). crowd reads it from the session's runner. A read never starts the session's Claude Code: before it runs, the runner asks a separate, short-lived one with no hooks, tools or MCP servers, which sends no prompt. Until this session's list is known, the list another session's Claude Code reported last is shown (`cached`): a workspace on another account or gateway may offer other models, so it is never used to refuse a change. With neither it is empty (`none`). `effort_levels` are the current model's; empty when it takes none. `permission_modes` offers `default` (Supervised), `acceptEdits` (Auto-accept edits) and, on a model that has it, `auto` (Auto). `auto_per_model` is false for a Codex session: Codex's Auto is its own reviewer, so it is offered, and taken by `set-agent-options`, on every model (crow#1872). `context_window` is the current model's window in tokens. `model_default` and `effort_default` are true when the session chose none. `model` and `effort` are then the ones in effect, from your settings files, the environment and the model's own default (`"model": "claude-opus-5-6", "model_default": true, "effort": "high", "effort_default": true`), or null while the agent can't say, such as when a change back to the default waits for the turn to end.

| Arg / Flag   | Required | Description |
| ------------ | -------- | ----------- |
| `--session`  | yes      | Session UUID |

### `crow set-agent-options`

Change an SDK session's model, effort, permission mode or ultracode. The session keeps the change (ultracode aside), so every later start, restart or recovery of its runner uses it.

```bash
crow set-agent-options --session <uuid> --model opus --effort high
crow set-agent-options --session <uuid> --permission-mode acceptEdits
# → {"applied": "now", "checked": true, "effort": "high", "model": "opus", "permission_mode": "acceptEdits", "session_id": "<uuid>"}
crow set-agent-options --session <uuid> --model haiku
# → {"applied": "now", "checked": true, "effort": null, "model": "haiku", "note": "Effort is back to the default: Haiku takes no effort level.", ...}
crow set-agent-options --session <uuid> --model default --effort default
crow set-agent-options --session <uuid> --ultracode true
```

The running agent gets the change now when no turn runs (`applied: now`), or when the running turn ends (`after_turn`); with no runner it applies at the next start (`next_start`). `permission_mode` in the output is the mode Claude Code reports, which can differ from the one asked (a model without Auto mode, say). A model this session's Claude Code doesn't offer, an effort level the model doesn't support, Claude Code's Auto on a model without it (Codex's takes any model), and any other mode (`plan`, `bypassPermissions`) are refused. The model, the effort and Auto are checked against this session's own list, read from its runner when it runs. When that list isn't known (Claude Code hasn't run since crowd started), the change is saved unchecked: `checked` is false and `warning` says so. A new model keeps the session's effort only when that list shows the model offers it; otherwise the effort goes back to the model's default (`effort` null) and `note` says why, so no later start runs a model with an effort it lacks. `default` goes back to Claude Code's default model (`--model default`) or the model's default effort (`--effort default`), and the session keeps none. `--ultracode` turns Claude Code's standing workflow orchestration on or off, which can use many more tokens. It is the running agent's: refused when `get-agent-options` says `ultracode: null` (nothing running, another agent, or a Claude Code that doesn't report it), never kept on the session, and off again once the runner stops. Claude Code can leave it off, for a model without it say: `get-agent-options` has what is in effect. Terminal sessions are refused.

| Arg / Flag          | Required | Description |
| ------------------- | -------- | ----------- |
| `--session`         | yes      | Session UUID |
| `--model`           | no       | Model id, from `get-agent-options`, or `default` |
| `--effort`          | no       | The session's agent's level, or `default`. Claude Code: `low`, `medium`, `high`, `xhigh`, `max`. Codex: `none`, `minimal`, `low`, `medium`, `high`, `xhigh`. `crowd` checks it against the session's agent. |
| `--permission-mode` | no       | `default`, `acceptEdits` or `auto` |
| `--ultracode`       | no       | `true` or `false` |

At least one of `--model`, `--effort`, `--permission-mode` and `--ultracode` is needed.

---

## Maintenance Commands

CLI parity for the maintenance actions that used to be web-only — Settings → About's
maintenance group and the session-header host-app buttons. Each verb maps 1:1 to the RPC
method of the same name.

All of these need tmux on the daemon host. Without it the daemon answers
`… requires tmux on the daemon host`.

### `crow restart-manager`

Relaunch the Manager's agent process in place after it has exited (crash, kill, OOM). The
Manager session row and its UUID survive; only the dead terminal surface is replaced, so the
new terminal gets a fresh UUID.

```bash
crow restart-manager
```

Only the **primary** Manager session (`00000000-0000-0000-0000-000000000000`) is restarted —
secondary Manager sessions are untouched.

Returns `{"ok": true}`.

### `crow restart-tmux-server`

Restart the shared tmux server. **Destructive:** this kills every pane — every agent in every
session dies — then relaunches each persisted terminal (the Manager via its stored command,
work sessions via `claude --continue`).

```bash
crow restart-tmux-server
```

The web UI confirms first; from the CLI the caller owns that choice, the same stance as
`recreate-terminal`. There is no `--yes` flag.

Returns `{"ok": true}` as soon as the teardown is done — **the per-terminal rebuild continues
in the background**, so don't chain a `crow send` straight after this or you'll race a
half-rebuilt surface.

### `crow reload-tmux-config`

Reload the bundled tmux config into the running server (`tmux source-file`) without restarting
it. Non-destructive: windows, sessions, and running agents are unaffected.

```bash
crow reload-tmux-config
```

Returns `{"ok": true}`, or errors with `tmux server is not running` /
`bundled crow-tmux.conf not found`.

### `crow launch-agent`

Launch the session's coding agent in a terminal whose shell is ready.

```bash
crow launch-agent --terminal <uuid>
```

| Flag         | Required | Description   |
| ------------ | -------- | ------------- |
| `--terminal` | yes      | Terminal UUID |

Note this takes **only** `--terminal` — the terminal id alone identifies the surface, so unlike
`new-terminal` / `send` / `rename-terminal` there is no `--session` flag.

Returns `{"ok": true}`. The daemon applies this only to a terminal that is shell-ready and
still pending auto-launch; in any other state it is a silent no-op, so `ok` means the request
was **accepted**, not that an agent was started.

### `crow retry-readiness`

Re-arm the tmux readiness watch for a terminal whose first attempt timed out, with a longer
budget. Clears the Retry overlay in the UI.

```bash
crow retry-readiness --terminal <uuid>
```

| Flag         | Required | Description   |
| ------------ | -------- | ------------- |
| `--terminal` | yes      | Terminal UUID |

Takes only `--terminal`, like `launch-agent`. Returns `{"ok": true}`; the daemon applies it
only to a terminal that timed out or never reached shell-ready, so `ok` again means
"accepted", not "applied".

### `crow open-in-vscode`

Open the session's primary worktree in VS Code on the daemon host.

```bash
crow open-in-vscode --session <uuid>
```

| Flag        | Required | Description  |
| ----------- | -------- | ------------ |
| `--session` | yes      | Session UUID |

Requires the `code` CLI on PATH (or a standard VS Code install) and a worktree attached to the
session. Returns `{"opened": true}`, or errors with `No worktree for session` /
`VS Code CLI not found`.

### `crow open-terminal`

Open a **macOS Terminal.app window** on the daemon host, cd'd to the session's primary
worktree.

```bash
crow open-terminal --session <uuid>
```

| Flag        | Required | Description  |
| ----------- | -------- | ------------ |
| `--session` | yes      | Session UUID |

This is **not** a Crow terminal tab — use [`crow new-terminal`](#crow-new-terminal) for that.
macOS only. Returns `{"opened": true}`, or errors with `No worktree for session`.

`open-in-vscode` and `open-terminal` launch a GUI app on the host, so the daemon restricts them
to local callers. The CLI always qualifies: it reaches the daemon over its `0600` Unix socket,
not the network `/rpc` endpoint.

---

## Inspection & Analytics

Read-only reads of the daemon's own state, plus the one idempotent rebuild verb. All local.

### `crow get-scorecard`

Print the private efficiency scorecard.

```bash
crow get-scorecard | jq '{telemetryEnabled, snapshotCount}'
```

Takes no flags. The result object **is** the scorecard — grade, weekly rollups, baseline medians, per-session rows, and Manager usage weeks — not a wrapper around one. Grading runs daemon-side so the CLI, web, and desktop can never drift apart.

Each week also counts what became of its PRs. None of it is graded or multiplied into a score:

```bash
crow get-scorecard | jq '.currentWeek | {sessionsShipped, mergedPRCount, mergeRate, revertCount, postMergeFixCount, alignmentFactor}'
```

`postMergeFixCount` is the PRs that a later commit on the default branch names as a cause (`Regression from #12`, `broken by #12`, `caused by #12`, `Fixes #12`). A fix that doesn't name the PR it repairs isn't counted. `mergeRate` is `null` when no PR merged or closed, and `alignmentFactor` when nothing shipped.

With telemetry disabled the result is an empty shell; check `telemetryEnabled` and `snapshotCount` before reading grades. All timestamps are **epoch milliseconds**, not ISO 8601.

The `attention` block (crow#1812) measures how often sessions needed you, per merged PR. It is computed from the sessions' attention records and their snapshots, so it is there with telemetry off too. Its keys are snake_case, unlike the rest of the scorecard. `weeks` runs oldest first: the last row is this week, so `jq '.attention.weeks[-1]'` reads it.

```bash
crow get-scorecard | jq '.attention.weeks[-1]'
# → {"week_start": "2026-12-14", "week_start_millis": 1797206400000, "merged": 3, "merged_untouched": 1,
#    "not_measured": 0, "untouched_share": 0.3333333333333333, "touches_per_merged_pr_median": 2,
#    "touches_per_merged_pr_mean": 2.3333333333333335, "asks": 4, "needs_you_wait_p50_s": 30, "needs_you_wait_p90_s": 86,
#    "no_merges": false}
```

| Key | Meaning |
| --- | ------- |
| `weeks[]` | This ISO week (Monday start, local time) and the four before it |
| `merged` | Merged PRs this week with at least one measured SDK session behind them. A PR is the unit: a session behind two merged PRs counts for each |
| `merged_untouched` | Of those, the PRs whose sessions you never touched after the kickoff |
| `not_measured` | Merged PRs this week with no measured session behind them (terminal sessions, Managers, sessions from before crow#1812). Left out of every rate |
| `untouched_share` | `merged_untouched / merged` |
| `touches_per_merged_pr_median`, `_mean` | Touches per merged PR, summed over its measured sessions |
| `asks` | Resolved "needs you" asks of those sessions |
| `needs_you_wait_p50_s`, `_p90_s` | Percentiles of those asks' waits, in seconds |
| `no_merges` | `true` for a week with no measured merges. Its rates are `null`, never zero |
| `baseline` | The median of each rate over the prior four weeks that had merges, with `weeks_available` (0 to 4) |
| `coverage` | What is measured: SDK sessions only |


### `crow get-merge-numbers`

Print what each merge costs, per repo and day, and the last run of each eval suite on this machine: the data behind the Scorecard's Pipeline and Evals cards.

```bash
crow get-merge-numbers --repo acme/api | jq '.pipeline.repos[0].recent'
# → {"from": "2026-03-19", "to": "2026-03-20", "merged": 12, "suites_per_merged_pr": 1.4, "unasked_suites": null,
#    "branch_updates_per_merge": 0.8, "ship_to_merge_minutes": 12.5, "person_wait_minutes": 190, "needed_person": 7}
crow get-merge-numbers | jq '.evals[] | {suite, command, at: .last.at, passed: .last.passed, total: .last.total}'
```

| Flag | Required | Description |
| ---- | -------- | ----------- |
| `--repo` | no | Only this repo, as `owner/name` |

`pipeline` has the `targets`, and per repo its `recent` numbers, its own `normal`, the standing `alerts`, and up to 30 `days`, newest first, in UTC. `null` means a number can't be given, such as a rate on a day with no merges. `person_wait_minutes` has no target, so its `targets` entry is `null` too. In `evals`, a suite that never ran here has a `null` `last`, and `command` says how to run it. The verb only reads what crowd last counted: it calls no GitHub and starts no eval. How each number is counted, and why it can differ from `gh run list`: [What each merge costs](merge-numbers.md).

### `crow rebuild-scorecard`

Backfill analytics snapshots for sessions recorded before snapshotting existed, recompute the Manager weekly rollups, and refresh the capture-status line.

```bash
crow rebuild-scorecard
```

Takes no flags. Returns `{"rebuilt": true}`. Idempotent, and overlapping callers coalesce into a single rebuild rather than racing the same database — success is only ever reported for work that actually ran. Errors when telemetry is disabled, since there is no database to rebuild from. Uses an extended timeout; a first rebuild over a large history is not instant.

### `crow get-state`

Print the daemon's entire render-state snapshot in one call.

```bash
crow get-state | jq 'keys'
```

Takes no flags. The result object **is** the snapshot: `sessions`, `terminals`, `worktrees`, `links`, `hookStates`, `terminalReadiness`, `prStatus`, `reviewRequests`, `assignedIssues`, `remoteControlActiveTerminals`, `remoteControlEnabled`, `activeTerminalID`, and `config`. Credentials (Jira token, gateway auth headers, web-password hash and salt) are stripped before transport.

This is deliberately everything at once, and it is large — the snapshot carries every assigned issue's full body text, and the socket caps a response at 1 MB. On a busy install the command fails with a message naming the narrower reads. Prefer `crow list-sessions`, `crow get-session --session <uuid>`, `crow list-links`, or `crow list-terminals` when you want one slice.

### `crow list-artifacts`

List a session's artifacts: the images and videos its agent dropped in its artifacts directory, and the decision pages it published.

```bash
crow list-artifacts --session <uuid>
```

| Flag        | Required | Description  |
| ----------- | -------- | ------------ |
| `--session` | yes      | Session UUID |

Returns, newest first:

```json
{
  "dir": "/var/folders/.../crow/artifacts/<session-uuid>",
  "files": [
    {
      "name": "demo.mp4",
      "kind": "video",
      "size": 48213377,
      "mtime": "2026-12-06T10:16:40Z",
      "url": "/artifacts/<session-uuid>/demo.mp4",
      "path": "/var/folders/.../crow/artifacts/<session-uuid>/demo.mp4"
    },
    {
      "name": "shot.png",
      "kind": "image",
      "size": 20418,
      "mtime": "2026-07-27T10:14:02Z",
      "url": "/artifacts/<session-uuid>/shot.png",
      "path": "/var/folders/.../crow/artifacts/<session-uuid>/shot.png"
    }
  ],
  "images": [
    {
      "name": "shot.png",
      "size": 20418,
      "mtime": "2026-07-27T10:14:02Z",
      "url": "/artifacts/<session-uuid>/shot.png",
      "path": "/var/folders/.../crow/artifacts/<session-uuid>/shot.png"
    }
  ],
  "pages": [
    {
      "kind": "page",
      "url": "https://claude.ai/artifact/…",
      "surface": "crow-backlog-brief",
      "title": "Backlog Brief",
      "last_run": "2026-12-11T09:02:11Z",
      "registered_at": "2026-12-04T09:01:40Z",
      "session": "<session-uuid>",
      "session_name": "backlog brief",
      "items": "/Users/me/Dev/.claude/backlog-brief/acme/published/items.json",
      "decisions": "/Users/me/Dev/.claude/backlog-brief/acme/rounds/r20261211/raw/decisions",
      "run_id": "r20261211",
      "run_at": "2026-12-11T09:00:00Z",
      "item_count": 3,
      "waiting": 2,
      "waiting_ids": ["r20261211-acme-web-9", "r20261211-acme-web-12"],
      "decisions_at": "2026-12-11T10:00:04Z",
      "problem": null
    }
  ]
}
```

`files` lists every artifact the web UI can show, each with a `kind` of `image` (PNG, JPG, GIF, WEBP, SVG) or `video` (MP4, WEBM, MOV). `images` is the images alone, in the shape it had before videos were served, so older clients see no change. `path` and `dir` are absolute on-disk locations — use these from a shell. `url` only resolves against the daemon's own web server and is there for the web UI, which streams videos from it with byte ranges so they seek. Images the agent only opened, which Crow copies there to show in the SDK view (`viewed-<hash>.png`), aren't listed. The directory is the one agents see as `$CROW_ARTIFACTS_DIR`; it lives under `$TMPDIR` and does not survive a reboot.

`pages` lists the decision pages the session registered with `crow page register` (whose `--session` defaults to `$CROW_SESSION_ID`), newest run first, with `kind: "page"` and the fields `crow page list --session <uuid>` gives each one. `url` is the page's claude.ai address, which the web UI opens in a new tab; it's never served from the daemon. `waiting` is the number of items still waiting on a person (null when the page has no `items.json`). If the registry can't be read, `pages` is empty and `crow page list` says why.

---

## Notification Commands

Read and write `AppConfig.notifications` — the same settings the web Settings → Notifications tab edits. Writes land under the shared config lock, and the daemon's config poll broadcasts a `configReloaded` event, so an open web tab refreshes within a couple of seconds.

Notifications cascade: one fires only if `globalMute` is off, the matching global category toggle is on, **and** the per-event toggle is on.

The seventeen events are `taskComplete`, `agentWaiting`, `reviewRequested`, `changesRequested`, `checksFailing`, `autoWorkspaceCreated`, `autoMergeEnabled`, `autoMergeBlocked`, `autoRebasePushed`, `autoRebaseConflicts`, `autoRebaseStuck`, `claudeOutsideReadsBlocked`, `agentExited`, `agentRuntimeFallback`, `ciQueueDecision`, `reviewFailed`, and `configReloaded`.

### `crow notifications get`

Show the global toggles, every event's effective settings, the built-in and custom sound names, and whether the config was readable. Events absent from `config.json` are reported with the defaults they will actually fire with.

```bash
crow notifications get
crow notifications get --event checksFailing
```

| Flag      | Required | Description                             |
| --------- | -------- | --------------------------------------- |
| `--event` | no       | Restrict the event list to one event    |

Returns:

```json
{
  "notifications": {
    "global_mute": false,
    "sound_enabled": true,
    "system_notifications_enabled": true,
    "events": {
      "taskComplete": {
        "enabled": true,
        "sound_enabled": true,
        "system_notification_enabled": true,
        "sound_name": "Glass"
      }
    },
    "available_sounds": ["Basso", "Blow", "..."],
    "custom_sounds": [
      {"name": "Office-Bell", "file": "Office-Bell.wav", "url": "/sounds/Office-Bell.wav"}
    ],
    "config_readable": true
  }
}
```

`--event` narrows `events` to one entry but always keeps the global toggles — `global_mute` can be the reason an event never fires. `config_readable` is `false` when `config.json` exists but could not be decoded, meaning the values shown are defaults rather than your real settings.

### `crow notifications set`

Change global toggles, one event's settings, or both. Only the provided flags change; everything else keeps its value.

```bash
crow notifications set --global-mute
crow notifications set --no-global-mute --sound-enabled
crow notifications set --event checksFailing --event-sound-name Hero --no-event-sound-enabled
crow notifications set --voice-enabled --voice-name Samantha --voice-rate 1.1
crow notifications set --event agentWaiting --event-voice-template "{session} needs you"
```

| Flag                                       | Required | Description                                                    |
| ------------------------------------------ | -------- | -------------------------------------------------------------- |
| `--global-mute` / `--no-global-mute`       | no       | Master mute — suppresses every sound and system notification    |
| `--sound-enabled` / `--no-sound-enabled`   | no       | Global sound-playback toggle                                    |
| `--system-notifications-enabled` / `--no-…`| no       | Global system-notification toggle                               |
| `--event`                                  | no       | Event to change — required by every `--event-*` flag            |
| `--event-enabled` / `--no-event-enabled`   | no       | Whether this event notifies at all                              |
| `--event-sound-enabled` / `--no-…`         | no       | Whether this event plays a sound                                |
| `--event-system-notification-enabled` / `--no-…` | no | Whether this event posts a system notification                  |
| `--event-sound-name`                       | no       | Sound for this event — a built-in or custom name, matched case-insensitively |
| `--voice-enabled` / `--no-voice-enabled`   | no       | Global spoken-notification toggle (off by default)              |
| `--voice-name`                             | no       | Voice by name (e.g. `Samantha`); `""` for the system default    |
| `--voice-rate`                             | no       | Speech rate, 0.5–2 (1 = normal)                                 |
| `--voice-volume`                           | no       | Speech volume, 0–1                                              |
| `--chime-before-voice` / `--no-…`          | no       | Play the chime, then speak (otherwise the voice replaces it)    |
| `--event-voice-enabled` / `--no-…`         | no       | Whether this event is spoken                                    |
| `--event-voice-template`                   | no       | What this event says; placeholders `{session}` `{repo}` `{pr}` `{event}` `{title}` `{body}`; `""` resets |

Returns the resulting settings in the same shape as `get`, plus `"saved": true`.

Notes:

- Every toggle is a `--flag` / `--no-flag` pair; **omitting** it leaves the stored value alone. `--flag --no-flag` together is rejected rather than silently resolved.
- The global toggle is `--system-notifications-enabled` (plural) and the per-event one is `--event-system-notification-enabled` (singular). The flag names mirror the config field names, which differ the same way.
- `--event-sound-name` accepts the names listed under `available_sounds` (the 14 built-ins plus any custom sounds in the library), matching the Settings sound picker. A config that already stores a missing custom name or a leftover file path keeps it — reads never validate — and playback falls back to a default until you pick another sound.
- Only the event you name is written to `config.json`. Events you never touch stay absent and keep following the current defaults — a globals-only `set` leaves `eventSettings` alone entirely.
- Each write seeds the entry from the event's real default before applying your flags, so `set` never has to be told a sound just to change a toggle. Hand-editing has no such help: an event entry written without `soundName` falls back to `Glass` rather than that event's default (see [configuration.md](configuration.md#notifications)).

### `crow notifications add-sound`

Copy a `.wav`, `.mp3`, or `.aiff` file (up to 2 MB) into Crow's sound library (`~/Library/Application Support/crow/sounds/`). Local-only — the daemon reads a path on the host. The Settings tab uploads bytes over HTTP instead.

```bash
crow notifications add-sound ~/Music/office-bell.wav
crow notifications add-sound ~/Music/ding.wav --name "Office Bell"
```

The stem (or `--name`) becomes the value `--event-sound-name` and the Settings picker accept. Dropping a valid file into the sounds directory also lists it on the next `get`.

### `crow notifications remove-sound`

Delete a custom sound from the library by name. Events that still reference it keep the name in `config.json`; playback falls back to a default until you pick another.

```bash
crow notifications remove-sound Office-Bell
```

### `crow notifications devices`

List the phones and browsers that get push notifications with Crow closed. Push is turned on from the device itself, in Settings → Notifications → Push ([setup](configuration.md#push-to-a-phone)), so there is no verb to add one.

```bash
crow notifications devices
```

`last_error` says why the last push failed. A device whose browser dropped its subscription disappears from the list. Addresses and keys are never printed.

### `crow notifications set-device`

Choose what a device gets: `needs_you` (the default) or `all`.

```bash
crow notifications set-device 3F2504E0-4F89-41D3-9A0C-0305E82C3301 --events all
```

### `crow notifications remove-device`

Stop push to a device. Its browser unsubscribes the next time it opens Crow.

```bash
crow notifications remove-device 3F2504E0-4F89-41D3-9A0C-0305E82C3301
```

### `crow notifications test-push`

Send a test push to one device, or to all without `--device`. It is sent while muted too, and tried once.

```bash
crow notifications test-push
crow notifications test-push --device 3F2504E0-4F89-41D3-9A0C-0305E82C3301
```

---

## Webhook Commands

Post an agent's last reply to Slack, Discord or a bot when it finishes a turn, and say when a session begins to wait on you (ADR 0054). `crowd` sends it, and the agent isn't told. Nothing is sent until the trial is on: `crow flag on session.webhooks`. What is sent, and how routes work: [configuration](configuration.md#webhooks).

### `crow webhook set`

Add a webhook, or replace the one with this name. Its routes stay, its headers are replaced. Local-only.

```bash
crow webhook set team-slack                                # asks for the address, hidden
crow webhook set grok-bot --header Authorization           # also asks for the header's value
crow webhook set grok-bot --stdin < ~/private/grok-bot.txt # line 1: address; then "Name: value" lines
```

There is no flag for the address or a header's value: the shell history would keep it. Run this yourself rather than through an agent, or it lands in the agent's context.

| Flag       | Required | Description                                                     |
| ---------- | -------- | --------------------------------------------------------------- |
| `--format` | no       | `auto` (default, by the address), `json`, `slack` or `discord` |
| `--header` | no       | Name of a header to send. Repeatable                            |
| `--stdin`  | no       | Read the address and headers from stdin                         |

### `crow webhook route`

Choose the webhook for the default, a workspace, a repo or a session. Give a webhook's name, `off` to send nothing, or `inherit` to remove the route. The nearest route wins and replaces the wider ones.

```bash
crow webhook route grok-bot --default
crow webhook route team-slack --workspace Corveil
crow webhook route off --repo corveil/crow
crow webhook route team-slack --session a1b2c3d4-e5f6-7890-abcd-ef1234567890
crow webhook route inherit --session a1b2c3d4-e5f6-7890-abcd-ef1234567890
```

### `crow webhook list`

The webhooks, how each one's last delivery went, and the routes. With `--session`, `resolved` says where that session's reply goes and which route decided. Addresses and header values are never printed.

```bash
crow webhook list
crow webhook list --session a1b2c3d4-e5f6-7890-abcd-ef1234567890
```

### `crow webhook test`

Send a sample message, tried once. It works with the trial off.

```bash
crow webhook test team-slack
```

### `crow webhook remove`

Remove a webhook. Refused while a route uses it.

```bash
crow webhook remove team-slack
```

---

## Skin Commands

Web UI skins (CROW-1334) — the palettes Settings → General offers. Built-ins ship with `crowd`; custom skins are JSON files in `~/Library/Application Support/crow/skins/` in the same format (see [`docs/web-skins.md`](web-skins.md)). Every write reaches open browsers within ~10 seconds, without a `crowd` restart. Validation errors (unknown token, a non-color where a color is required, `var()` in a `--term-*` token) block a write; contrast problems only warn — they come back under `warnings` with the measured ratio and are echoed to stderr.

### `crow skin list`

```bash
crow skin list
# {"skins":[{"id":"corveil","name":"Corveil","builtin":true,"modes":["dark","light"]}, ...],"default":"corveil","store":"…/crow/skins"}
```

`default` is what a browser that hasn't picked a skin uses.

### `crow skin get`

Every token, resolved against Corveil (a skin file only holds what it changes), plus `builtin` and any contrast `warnings`.

```bash
crow skin get --id graphite
```

### `crow skin create`

Copy a skin under a new name and apply overrides. `--set` is the dark palette, `--set-light` the light one; `TOKEN` may drop its leading dashes. `--id` defaults to the name, lowercased and dashed. `--set-light` on a dark-only source gives the new skin a light mode built on Corveil's light palette.

```bash
crow skin create --from corveil-classic --name "Dusty" --set accent=#7AA2F7
crow skin create --from graphite --name "Graphite Warm" --id graphite-warm \
  --set accent=#D9A55B --set-light accent=#8A5A14
```

A custom skin's id may not be a built-in's.

### `crow skin add`

Validate a skin file and copy it into the store. A malformed or invalid file is rejected with the reason (`missing required key "id"`, `dark: --accent must be a color, got "12px"`, …). Local-only — the daemon reads a path on the host.

```bash
crow skin add ~/skins/dusk.json
crow skin add ~/skins/dusk.json --id dusk-2
```

### `crow skin export`

Write a skin as a complete skin file — every token, resolved — to stdout or `--out`. A good starting point for hand-editing; `add` it back under a new `--id`.

```bash
crow skin export --id graphite --out ~/skins/graphite.json
```

### `crow skin remove`

Delete a custom skin. Built-ins are refused. Browsers using it fall back to the default; if it *was* the default, the default is cleared (`default_cleared: true`).

```bash
crow skin remove --id dusty
```

### `crow skin default set | clear`

The daemon-wide default skin (`webDefaultSkin` in `config.json`). A per-browser choice in Settings still wins; the picker's first entry, **Default (…)**, follows this.

```bash
crow skin default set graphite
crow skin default clear
```

---

## Page Commands

The decision-page registry (CROW-1712): which decision pages this machine published, at `{devRoot}/.claude/pages.json`. `/crow-triage`, `/crow-backlog-brief` and `/crow-release` register their page on every publish, and `/crow-control-room` publishes one page that lists them. A page's items and decisions follow the [decision-page contract](decision-pages.md); the registry only records where they are, and reads them on every `list` and `get`. MCP's `list_pages` and `get_page` read the same two verbs ([MCP → Decision pages](mcp.md#decision-pages-list_pages-and-get_page)).

### `crow page register`

Record a page, keyed by its URL. Registering the same URL again updates it in place: `last_run` becomes now, `surface` and each flag you pass replace what was stored, and a flag you leave out keeps it. `--items` is the page's local `published/items.json`, checked now: a file that isn't a `decision-page/1` envelope is refused. `--decisions` is where the skill reads the page's decisions back (the `decisions/` folder `ArtifactData list` writes with `out_dir`, or one JSON file); it may not exist yet. `--session` defaults to `$CROW_SESSION_ID`. Relative paths resolve against the current directory. Local-only: the daemon reads the paths, so a remote `/rpc` caller is refused.

```bash
crow page register --surface crow-triage --url https://claude.ai/artifact/CGuQYfkktKUpf7ZGxFDdxZ \
  --items .claude/triage/corveil-ci/published/items.json --decisions .claude/triage/corveil-ci/raw/decisions
# {"created":true,"page":{"url":"https://claude.ai/artifact/CGuQYfkktKUpf7ZGxFDdxZ","surface":"crow-triage","title":"CI Ticket Triage",
#   "last_run":"2026-12-11T15:02:11Z","session":"…","waiting":15,...},"registry":"…/.claude/pages.json"}
crow page register --surface crow-release --url https://claude.ai/artifact/… --title "Release api v2.4.0"
```

A page with no `--items` is listed with no counts.

### `crow page list`

Every registered page, newest `last_run` first. `--surface` and `--session` filter.

```bash
crow page list
crow page list --surface crow-backlog-brief
```

Each page has `url`, `surface`, `title` (from its `items.json`, else the registered one), `last_run`, `registered_at`, `session` and `session_name` (while the session exists), the registered `items` and `decisions` paths, `run_id` and `run_at` from its `items.json`, `item_count`, and `waiting` with `waiting_ids`. An item **waits on a person** when its decision doc is missing, or has no `status` the item offers and no note. `decisions_at` is when the last read-back happened; until the first one, every item counts as waiting. A page whose `items.json` can't be read has null counts and says why in `problem`.

### `crow page get`

One page's items, in page order, each with the decision on it (CROW-1716). `page` is the page as `crow page list` shows it, read at the same moment, so `items` agrees with `waiting`.

```bash
crow page get --url https://claude.ai/artifact/CGuQYfkktKUpf7ZGxFDdxZ
# {"page":{"url":"https://claude.ai/artifact/CGuQYfkktKUpf7ZGxFDdxZ","surface":"crow-triage","waiting":1,"waiting_ids":["9"],...},
#  "items":[{"id":"7","waiting":false,"decision":{"status":"go","note":"","by":"u_01HZX4Q7K2M9","at":"2026-12-11T10:41:07Z",
#             "ticket":"https://github.com/acme/api/issues/622"},"item":{"id":"7","title":"Fix the stale `latest` tag",...}},
#           {"id":"9","waiting":true,"decision":null,"item":{"id":"9",...}}]}
crow page get --url https://claude.ai/artifact/CGuQYfkktKUpf7ZGxFDdxZ | jq -r '.items[] | select(.waiting) | .item.title'
```

Each entry is `{id, waiting, decision, item}`. `item` is the item as the page's `items.json` holds it, every field included. `decision` is its decision doc from the last read-back (`{status, note, by, at}`, plus `ticket`, `result` and `corveil` once Claude acted), or `null` when it has none. `waiting` is true when the item waits on a person, the rule `list` counts by. `items` is `null` when the page registered no `items.json` or its `items.json` can't be read (`page.problem` says why); a page with no items has `[]`. An unregistered URL is an error.

### `crow page remove`

Forget a page. The claude.ai page, its decisions and the skill's folder are untouched, and the skill's next publish registers it again.

```bash
crow page remove --url https://claude.ai/artifact/CGuQYfkktKUpf7ZGxFDdxZ
```

---

## Release Commands

One record per release, and a recipe for how each repo releases (crow#2015, [ADR 0046](adr/0046-one-record-per-release-and-a-recipe-per-repo.md)). `crowd` keeps both in Application Support. It follows a planned release from its tag to what is live (crow#2016). [Releases](releases.md) explains all of it, with the recipe format. **No verb tags, approves or deploys.** The operator approves on the release's card in the web UI, while the trial `release.approvals` is on, and `crowd` then pushes the tag ([Approving on the card](releases.md#approving-on-the-card)).

`--release` is `owner/name@version`, with the version spelled as the tag will be. A write records the session it ran in (`$CROW_SESSION_ID`). Every verb about one release prints `{"release": {…}}`, the whole record.

### `crow release plan`

Record a release: pin its commit and list the changes since the last tag. It needs a local clone of the repo in a workspace folder, fetches `origin` into it, and asks GitHub which pull request each commit came from. If either can't answer, nothing is recorded.

```bash
crow release plan --release acme/api@v0.6.0
# {"created":true,"warnings":[],"release":{"id":"acme/api@v0.6.0","commit":"4f2c91a…","since":"v0.5.9",
#   "changes":[{"id":"#612","pr":612,"title":"Move the sessions table","author":"sam","commits":["9be1…"],…}],
#   "holds":[],"questions":[],"after":[],"blockers":[],"recipe":{"version":2,"status":"draft","current_version":2},…}}
crow release plan --release acme/api@v0.6.0 --commit main --move       # pin it to the new tip of main
crow release plan --release acme/api@web-v1.0 --since 4f2c91a          # no earlier web-v tag
crow release plan --release acme/api@v0.6.0 --read "aws ecs describe-services --cluster acme"   # a check it needs
crow release plan --release acme/api@v0.6.0 --no-tag "22:00-06:00" --no-tag "sat,sun 00:00-24:00"   # not in these hours
```

`--commit` and `--since` take a SHA, or a tag or branch of `origin`; a branch never means your local one. A tag wins over a branch of the same name, with a warning: `origin/<name>` is the branch. Planning again lists the changes again and keeps the pin, holds, questions and order, and a start you chose with `--since` (`since_chosen`). A start Crow found can move to a newer tag, which is a warning. Another commit needs `--move`. Refused: a version `origin` already has a tag for, a commit that isn't on a branch `origin` has now, and a release Crow has already acted on. `--session` and `--page` set the record's session and page; a new plan takes `$CROW_SESSION_ID`. `--read` (repeatable) lists a read-only check the release needs that isn't in the recipe. Crow doesn't run it. `--no-tag` (repeatable) names hours in which the card won't let it be tagged, in this Mac's time; they stay until you pass others, or `--no-tag none`.

### `crow release watch`

Look at a release on GitHub now, and go on following it. Crow follows a planned release by itself, so this is for an answer right away, or for one it stopped looking at (`"watching": false`). It only reads. A look that failed is in `warnings`. The [states](releases.md#following-a-release) are in the releases guide.

```bash
crow release watch --release acme/api@v0.6.0 | jq '.release.watch | {state, reason, detail}'
# {"state":"live","reason":null,"detail":"'Deploy to production' passed. https://api.example.com/version answers with this version"}
```

### `crow release add-read`

Note a read-only check that a planned release turned out to need. It is listed in `reads` with `"added_after_plan": true`, and Crow doesn't run it.

```bash
crow release add-read --release acme/api@v0.6.0 --check "aws logs tail /acme/api --since 10m"
```

### `crow release note`

Note what the session found out, for the [release's card](releases.md#the-release-card). Crow runs none of it. `--kind` is one of:

| `--kind` | `--name` | `--result` |
|---|---|---|
| `risk` | A change in the list: `#612`, `612` or a SHA. `--note` says why it is risky | none |
| `check` | What was checked | `passed` or `failed` |
| `baseline` | What was measured before the deploy | `taken` or `missing` |
| `test` | What to test after it. `--does` says what it does, `--effect` what it changes | `open`, `passed`, `failed` or `skipped` |
| `later` | A check that waits for a date. `--when` says when it is due, `--test` which test's approval covers it, `--by` who does it, `--note` what to look at, and with a result the evidence | `open`, `passed`, `failed`, `skipped` or `not_needed` |
| `finding` | What the tests turned up | `open` or `filed` |
| `object` | What a test made in production. `--note` says how to clean it up | `left` or `cleaned` |

The same kind and name again replaces the note, and `--remove` takes it off. A check counts only for the commit that was pinned when you noted it.

```bash
crow release note --release acme/api@v0.6.0 --kind risk --name 612 --note "The migration locks the table"
crow release note --release acme/api@v0.6.0 --kind check --name "CI on the commit" --result passed
crow release note --release acme/api@v0.6.0 --kind test --name "Read the service log" --result open --effect none
crow release note --release acme/api@v0.6.0 --kind test --name "Create an order" --result open \
  --does "Places one TEST order in the test org and deletes it" --effect writes --effect spends
crow release note --release acme/api@v0.6.0 --kind later --name "errors#0" --result open --test "Read the service log" \
  --when deploy+1d --note "No new errors in the service log"
crow release note --release acme/api@v0.6.0 --kind later --name "errors#0" --result passed --note "0 errors in 24 hours, 14 the day before"
crow release note --release acme/api@v0.6.0 --kind finding --name "The total is off by a cent" --note "File it in acme/web" --result open
crow release note --release acme/api@v0.6.0 --kind object --name "Order 1042" --note "Delete it on the orders page" --result left
```

`--effect` is `writes`, `spends` or `reaches_people`, repeatable, or `none` alone for a test that only reads. With `release.approvals` on, the operator approves those words: other words need a new approval, and a test with no `--effect` is listed as one nobody described. An approval covers one run of a test that changes something: note it `open` again before you run it again, and it needs another. A result leaves `--does` and `--effect` as they are. `crow release show` has the `approval` that covers each check, test and finding, or null, and the card's `approvals`:

```bash
crow release show --release acme/api@v0.6.0 | jq '.release | {reads, tests, findings, approvals: .card.approvals}'
```

With `release.approvals` on, Crow keeps the clock of a `later` check, from `deploy+1d` to `deploy+99d` after the version went live, and starts a session for it when an approval covers its test ([Checks that wait for a date](releases.md#checks-that-wait-for-a-date)). `--by person` is one only a person can do: Crow asks the operator. A failed, skipped or unneeded one says why in `--note`. What the operator said on the card can't be changed, only noted `open` again. Where each stands, and which session has it:

```bash
crow release show --release acme/api@v0.6.0 | jq -r '.release.card.later[] | [.name, .state, .due_at, .session] | @tsv'
```

Give a test that needs AWS the same name in `crow aws wait --step`, so the card can tell it from the tests that can run without it.

### `crow release rollback`

Write down the exact commands that roll a release back, or how running them went. It runs nothing, and needs the trial `release.approvals`. The operator approves those words on the card ([When a release fails](releases.md#when-a-release-fails)). Run them only while `rollback.approval` isn't null: those commands, in that order, once.

```bash
crow release rollback --release acme/api@v0.6.0 --note "Back to the task definition of v0.5.9" \
  --command "aws ecs update-service --cluster acme --service api --task-definition api:41" \
  --command "aws ecs wait services-stable --cluster acme --services api"
crow release show --release acme/api@v0.6.0 | jq .release.rollback.approval
# "rollback-1"
crow release rollback --release acme/api@v0.6.0 --result done --note "api:41 is stable"
```

`--command` is one plain line and repeatable, in order. Other commands than before end the approval, and need a new one. `--result` is `done` or `failed`. Until it is reported, no other release of the repo or its lane can be tagged. `--remove` takes the commands away.

### `crow release urls`

The version URLs in the recipes, and which of them Crow may read. Only the operator allows one, in the web UI under Settings → Integrations → Releases.

```bash
crow release urls --repo acme/api
# {"urls":[{"repo":"acme/api","url":"https://api.example.com/version","in_recipe":true,"allowed":false,"allowed_at":null}],"unreadable":[]}
```

### `crow release changes`

What a release of the repo would ship, recording nothing. It starts at the last `v*` tag; for other tag names, pass `--since`.

```bash
crow release changes --repo acme/api | jq -r '.changes[] | "\(.id) \(.title)"'
```

### `crow release hold`, `ask` and `clear`

A hold says the release must not be tagged. A question blocks it until it is answered. `--change` names a pull request or a commit in the list, but the whole release is blocked either way. `clear` ends one by its id. A question needs `--note`, its answer. Both stay in the record.

```bash
crow release hold --release acme/api@v0.6.0 --change 612 --reason "The migration locks the table"
crow release ask --release acme/api@v0.6.0 --question "Is the old worker drained?"
crow release clear --release acme/api@v0.6.0 --id h1
crow release clear --release acme/api@v0.6.0 --id q1 --note "Yes, since Tuesday"
```

### `crow release order`

Make a release wait until another one is live. Both must be planned, and a circle is refused. `--remove` undoes it.

```bash
crow release order --release acme/app@v3.1.0 --after acme/infra@v0.9.0
crow release order --release acme/app@v3.1.0 --after acme/infra@v0.9.0 --remove
```

### `crow release list` and `show`

`list` has one row per release, newest first, with its `state` (null before Crow's first look) and its `blockers` (`{kind, id, change, text}`, `kind` one of `hold`, `question`, `after`). `unreadable` names each record or recipe whose file is damaged, and where it is. `show` prints one whole record. `closed`, `replaced` and `stopped` say how one ended; a hold, question or test that went to another release has `moved_to`, and its copy there `from`. With the trial `release.approvals` on, `card.approvals` has what waits on the operator: `offers` with their `locks`, and `choices` after a failure.

```bash
crow release list --repo acme/api | jq '.releases[] | {id, state, change_count, blockers}'
crow release show --release acme/api@v0.6.0
```

### `crow release recipe set` and `show`

Save a repo's recipe as a draft, from a JSON file or stdin (`-`), and read it back. The [format](releases.md#the-recipe) takes three kinds of check: `github_job`, `version_url` and `release_files`. Anything else is refused with a reason, a shell command included. A change is a new version and a draft again; the same recipe changes nothing (`"saved": false`).

```bash
crow release recipe set --repo acme/api --file recipe.json
# {"repo":"acme/api","version":3,"status":"draft","saved":true,"lane_shared_with":["acme/infra"],"recipe":{…},"warnings":[]}
crow release recipe show --repo acme/api
crow release recipe show --repo acme/api --recipe-version 2
```

---

## Workspace Commands

Read and write `AppConfig.workspaces` — the same list the web Settings → Workspaces tab edits. Writes land under the shared config lock, and the daemon's config poll broadcasts a `configReloaded` event, so an open web tab refreshes within a couple of seconds.

A workspace maps to a directory under the dev root and decides which forge its repos live on, where its tickets come from, and what extra context its sessions get.

`--workspace` accepts a **workspace name (case-insensitive) or a workspace UUID**. A name that matches more than one workspace is an error rather than a guess — nothing enforced name uniqueness before these verbs, so an older `config.json` can hold duplicates.

The per-workspace **AI gateway** is not managed here: it carries credentials and is local-only, so it stays with [`crow gateway`](#gateway-commands). These verbs preserve a workspace's stored gateway across every edit and report only whether one is set.

### `crow workspace list`

List every configured workspace.

```bash
crow workspace list
crow workspace list | jq '.workspaces[] | select(.task_provider == "jira") | .name'
```

Takes no flags. Returns `{"workspaces": [...], "config_readable": true}`, each entry in the shape shown under `get`. `config_readable` is `false` when `config.json` exists but could not be decoded, meaning the empty list is a fallback rather than the truth (the CLI also warns on stderr).

### `crow workspace get`

Show one workspace's full configuration.

```bash
crow workspace get --workspace Acme
crow workspace get --workspace 3f7c1a90-2b4e-4f18-9c33-5a1d0e6b8742
```

| Flag          | Required | Description                    |
| ------------- | -------- | ------------------------------ |
| `--workspace` | yes      | Workspace name or UUID         |

Returns:

```json
{
  "workspace": {
    "id": "3f7c1a90-2b4e-4f18-9c33-5a1d0e6b8742",
    "name": "Acme",
    "provider": "gitlab",
    "cli": "glab",
    "host": "gitlab.acme.io",
    "task_provider": "jira",
    "task_provider_explicit": true,
    "jira_site": "acme.atlassian.net",
    "jira_project_key": "PROPS",
    "jira_jql": "assignee = currentUser() AND statusCategory != Done",
    "jira_status_map": { "In Progress": "In Dev" },
    "always_include": ["acme/api"],
    "auto_review_repos": ["acme/web"],
    "exclude_review_repos": [],
    "merge_without_review_repos": [],
    "self_review_repos": [],
    "full_send_repos": [],
    "hold_merge_for_self_review": false,
    "custom_instructions": "Always run make test before pushing.",
    "review_blocking_severities": ["red"],
    "review_blocking_severities_explicit": true,
    "session_env": { "AWS_PROFILE": "dev" },
    "gateway_set": true,
    "gateway_base_url": "https://gw.acme.io"
  }
}
```

`task_provider` is the **effective** provider, so it falls back to `provider` when none is set; `task_provider_explicit` distinguishes "follow the code provider" from a task provider that happens to equal it. Unset optionals are explicit `null`s rather than missing keys. `gateway_set` and `gateway_base_url` are all a workspace payload ever reveals about its gateway — the auth header names and values are never included. Use `crow gateway get --workspace <name> --reveal` for those.

### `crow workspace repos`

List the repos cloned directly in a workspace's folder, `{devRoot}/{workspace}/` ([crow#1834](https://github.com/corveil/crow/issues/1834)). The web UI's New picks its repo from this list. It is the clones Crow's repo discovery (`GitManager.discoverRepos`) finds in that folder; worktrees are not listed. `crow spawn-child --repo` takes any of these. It also finds a repo through a worktree in the folder whose clone lives elsewhere, which this list leaves out, so a workspace holding only such worktrees lists none here though `crow spawn-child --repo` works in it.

```bash
crow workspace repos --workspace Corveil
crow workspace repos --workspace Corveil | jq -r '.repos[].name'
```

| Flag          | Required | Description            |
| ------------- | -------- | ---------------------- |
| `--workspace` | yes      | Workspace name or UUID |

Returns:

```json
{
  "workspace": "Corveil",
  "workspace_id": "3f7c1a90-2b4e-4f18-9c33-5a1d0e6b8742",
  "path": "/Users/jane/Dev/Corveil",
  "repos": [
    { "name": "api", "path": "/Users/jane/Dev/Corveil/api" },
    { "name": "crow", "path": "/Users/jane/Dev/Corveil/crow" }
  ]
}
```

A repo is a folder whose `.git` is a directory, so worktrees (whose `.git` is a file) aren't listed. Sorted by name. A workspace whose folder doesn't exist yet lists none.

### `crow workspace add`

Create a workspace. Only `--name` is required; every other field takes its documented default and can be set later with `edit`.

```bash
crow workspace add --name Acme
crow workspace add --name Acme --provider gitlab --host gitlab.acme.io \
  --task-provider jira --jira-site acme.atlassian.net --jira-project-key PROPS \
  --always-include acme/api --session-env AWS_PROFILE=dev
```

Takes `--name` plus every [field flag](#workspace-field-flags). Returns `{"workspace": {...}, "saved": true}`.

The name becomes a directory under the dev root, so it must be non-blank, must not contain `/` or `:`, must not be `.` or `..`, and must not collide case-insensitively with an existing workspace. Creating a workspace does not create its directory — the daemon scaffolds it at next launch.

### `crow workspace edit`

Change fields on an existing workspace. Only the provided flags change.

```bash
crow workspace edit --workspace Acme --host gitlab.acme.io
crow workspace edit --workspace Acme --always-include acme/api --always-include acme/web
crow workspace edit --workspace Acme --clear-always-include
crow workspace edit --workspace Acme --jira-status-in-progress "In Dev"
crow workspace edit --workspace Acme --name Acme2 --force
```

| Flag          | Required | Description                                                     |
| ------------- | -------- | --------------------------------------------------------------- |
| `--workspace` | yes      | Workspace name or UUID                                          |
| `--name`      | no¹      | New name — see the rename guard below                           |
| `--force`     | no       | Rename even when sessions or jobs reference this workspace      |

¹ At least one of `--name` or a field flag is required; `--force` alone is not a change.

Returns `{"workspace": {...}, "saved": <bool>}`, plus `renamed_from`, `orphaned_sessions` and `orphaned_jobs` when the name changed, and `manager_default_renamed` (the new name) when the renamed workspace was `defaults.managerWorkspace` — the default is stored by name, so a rename rewrites it (CROW-1386).

**Renaming is guarded.** Nothing stores a workspace id: a session is tied to its workspace only by its worktree living at `{devRoot}/{workspace}/{repo}`, and a job only by the `job.workspace` string. Renaming moves no directory, so it silently breaks AI-gateway resolution for those sessions, code-provider detection (which falls back to GitHub), job launches, and the `/crow-workspace` skill's config lookups — while the daemon scaffolds a *new* empty directory beside the old populated one. So a rename with live references is refused; `--force` proceeds and reports the counts.

**An idempotent edit is free.** If every value you pass already holds, the response is `"saved": false` and `config.json` is not rewritten — re-running the same command doesn't churn the file or chime "Config reloaded" in every open browser.

### `crow workspace remove`

Delete a workspace from the configuration.

```bash
crow workspace remove --workspace Acme
crow workspace remove --workspace Acme --force
```

| Flag          | Required | Description                                                     |
| ------------- | -------- | --------------------------------------------------------------- |
| `--workspace` | yes      | Workspace name or UUID                                          |
| `--force`     | no       | Remove even when sessions or jobs reference this workspace      |

Returns:

```json
{
  "removed": true,
  "id": "3f7c1a90-2b4e-4f18-9c33-5a1d0e6b8742",
  "name": "Acme",
  "worktree_dir_kept": "/Users/you/Dev/Acme",
  "gateway_discarded": true,
  "orphaned_sessions": 0,
  "orphaned_jobs": 0,
  "manager_default_cleared": false
}
```

Notes:

- This removes the **config entry only**. The workspace directory under the dev root, its worktrees, and its branches are left on disk — same as the web UI. `worktree_dir_kept` names the path so a script can clean up deliberately.
- Any AI gateway stored for the workspace is discarded with it, and there is no undo. `gateway_discarded` says whether one was lost; the CLI also warns on stderr.
- Like rename, removal is refused while sessions or jobs still reference the workspace unless `--force` is passed.
- Removing the workspace `defaults.managerWorkspace` names clears that default (CROW-1386), with or without `--force`; `manager_default_cleared` says so and the CLI warns on stderr. Settings → Workspaces' delete does the same.

### Workspace field flags

`add` and `edit` accept the same field flags.

| Flag                         | Description                                                                |
| ---------------------------- | -------------------------------------------------------------------------- |
| `--provider`                 | Code/PR host: `github` or `gitlab`                                          |
| `--host`                     | GitLab host, e.g. `gitlab.example.com` — GitLab workspaces only              |
| `--task-provider`            | Where tickets live: `github`, `gitlab`, `jira`, or `""` to follow the code provider |
| `--jira-site`                | Atlassian site, e.g. `acme.atlassian.net`                                   |
| `--jira-project-key`         | Jira project key, e.g. `PROPS`                                              |
| `--jira-jql`                 | JQL for this workspace's ticket board                                       |
| `--jira-status-backlog`      | Jira workflow status name for **Backlog**                                   |
| `--jira-status-ready`        | Jira workflow status name for **Ready**                                     |
| `--jira-status-in-progress`  | Jira workflow status name for **In Progress**                               |
| `--jira-status-in-review`    | Jira workflow status name for **In Review**                                 |
| `--jira-status-done`         | Jira workflow status name for **Done**                                      |
| `--clear-jira-status-map`    | Drop every Crow→Jira status mapping                                         |
| `--custom-instructions`      | Free text appended to this workspace's session prompts                      |
| `--custom-instructions-file` | Read `--custom-instructions` from a file; `-` reads stdin                   |
| `--review-instructions`      | Free text added to this workspace's **review**-session prompts (`""` clears) |
| `--review-instructions-file` | Read `--review-instructions` from a file; `-` reads stdin                   |
| `--always-include`           | Repo always listed in the prompt table (repeatable)                         |
| `--clear-always-include`     | Empty the always-include list                                               |
| `--auto-review-repo`         | Repo whose review requests auto-create a session (repeatable)               |
| `--clear-auto-review-repos`  | Empty the auto-review list                                                  |
| `--exclude-review-repo`      | Repo hidden from the review board (repeatable)                              |
| `--clear-exclude-review-repos` | Empty the exclude-from-reviews list                                       |
| `--merge-without-review-repo` | Repo whose PRs on Ship Crow may merge without a review (repeatable) |
| `--clear-merge-without-review-repos` | Empty the merge-without-review list                                 |
| `--self-review-repo` | Repo where a Crow review of your own PR posts a comment review and a `crow/review` status (repeatable) |
| `--clear-self-review-repos` | Empty the self-review list                                                 |
| `--default-merge`            | The merge setting this workspace's sessions start with: `ship`, `ask` or `hold` (`ask` when unset; see [The merge setting](#the-merge-setting-crow-merge-gate-crow-set-autonomy-crow-mark-wip)) |
| `--clear-default-merge`      | Go back to starting sessions as Ask me                                      |
| `--hold-merge-for-self-review` | Accepted and does nothing: Ship always waits for the merge gate            |
| `--ship-repo`                | Repo whose ticketless sessions in this workspace start as Ship (repeatable). `--full-send-repo` is its older name |
| `--clear-ship-repos`         | Empty the Ship list. `--clear-full-send-repos` is its older name             |
| `--cross-model-review`       | Review a PR with the other model family from its work session's agent (Claude Code ↔ Codex): `true` or `false` |
| `--session-env`              | `KEY=VALUE` exported into agents in this workspace (repeatable)             |
| `--clear-session-env`        | Drop every session env var                                                  |
| `--review-blocking-severity` | Review finding severity that forces `--request-changes`: `red`, `yellow`, or `green` (repeatable) |
| `--clear-review-blocking-severities` | Restore the default review blocking set (`red` + `yellow`)          |
| `--upload-session-logs`      | Upload this workspace's coding-session transcripts to Corveil, reusing its AI gateway for both URL and credential: `true` or `false` |
| `--pr-update-strategy`       | How this workspace's behind or conflicting PRs are updated: `rebase` or `merge`. Overrides `crow automation set --pr-update-strategy` |
| `--clear-pr-update-strategy` | Drop the override, so the workspace follows the global setting               |

Notes:

- **Clearing.** An optional scalar clears with an empty string — `--host ""` — matching the Settings form, where blanking a text input stores nothing. Lists and maps can't say "empty" that way, so they take an explicit `--clear-*` flag. `--jira-status-ready ""` clears just that one mapping.
- **Repeatable flags replace, they don't append.** Every `--always-include` on one invocation is the complete new list, matching `crow job edit --prompt`. Same for `--auto-review-repo`, `--exclude-review-repo`, `--merge-without-review-repo`, `--self-review-repo`, `--ship-repo`, `--review-blocking-severity`, and `--session-env`.
- **`--merge-without-review-repo` lets an unreviewed repo merge on green.** By default a PR on Ship waits for an approval. A listed repo also merges with an empty review decision, once every other gate is green and at least one check has run; changes requested, or any pending review request, still blocks. See [automation.md](automation.md#auto-merge).

  ```bash
  crow workspace edit --workspace Acme --merge-without-review-repo acme/tools
  ```
- **`--self-review-repo` lets a review of your own PR post its verdict.** GitHub refuses `--approve` and `--request-changes` from a PR's author, so a Crow review of a PR your `gh` account wrote couldn't post. In a listed repo (same `owner/*` globs, matched against the PR's base repo, any workspace counts) the review posts its body as a comment review and records the verdict as the `crow/review` commit status on the commit it read: `success` for Approve, `failure` for Request Changes. See [`crow review self-start`](#crow-review-self-start) and [`crow review post`](#crow-review-post). GitHub only. In a listed repo the daemon also starts a review of each new head of the PRs your work sessions open, holds the merge in a repo also listed with `--merge-without-review-repo` until `crow/review` is `success`, and prompts the work session when it turns `failure` (CROW-1767, see [Reviewing your own PRs](automation.md#reviewing-your-own-prs)). In an unlisted repo Crow never starts a review of your own PR. A work, review or job session can't change this list: `add` and `edit` send `$CROW_SESSION_ID` as `from_session`, and the daemon refuses (crow#1916).

  ```bash
  crow workspace edit --workspace rm --self-review-repo dgershman/pndr
  ```
- **`--default-merge` sets who merges by default** (crow#1977). Every new session in this workspace starts with it, unless its PR already carries `crow:merge` when Crow first sees it, or someone chose. Crow stores the setting when it first sees a session's PR, so changing the default doesn't move a PR that is already open. The session's workspace is the folder its worktree sits in. `crow workspace get` echoes `default_merge` (null when unset).

  ```bash
  crow workspace edit --workspace Acme --default-merge ship
  crow workspace edit --workspace Acme --clear-default-merge
  ```
- **`--ship-repo` makes a repo's ticketless sessions start as Ship** (same `owner/*` globs, matched against the session's PR, or its worktree's repo before there is a PR). One workspace's list never applies to another's sessions; a session with no worktree in a workspace folder matches its PR against every workspace's list. A session with a ticket, or whose setting someone chose, isn't affected. `crow workspace get` echoes it as `full_send_repos`.

  ```bash
  crow workspace edit --workspace Acme --ship-repo acme/docs
  ```
- **`--cross-model-review` reviews a PR with the other model family** (crow#1816). With it on, a review of a PR whose work session runs Claude Code is run by Codex, and one whose work session runs Codex by Claude Code. The workspace that counts is the work session's own, found the way its gateway is (worktree path, then repo slug). A PR with no local work session, or one whose session runs another agent, keeps the review agent from `crow agents set --review` (or the default). Off by default. A Codex review takes the review runtime like any review: on the SDK where this host can start Codex (crow#1875), else in a terminal. `crow workspace get` echoes it as `cross_model_review`.

  ```bash
  crow workspace edit --workspace rm --cross-model-review true
  ```
- **`--review-blocking-severity` decides which review findings block.** Unset means Crow's default, `red` + `yellow` — the rule every install had before this flag existed — so a workspace that never sets it is unchanged. `--clear-review-blocking-severities` returns to that default by **removing** the key, never writing a null or an empty list. **At least one severity must block**: a workspace where nothing gates the verdict approves every review, and with `autoMergeWatcherEnabled` on merges it too, so an empty set is rejected rather than stored. Non-blocking findings are still reported in the review body — only the verdict changes. `crow workspace get` echoes the *effective* list plus `review_blocking_severities_explicit`, which separates "inheriting the default" from "pinned to red + yellow".

  This is **advisory**. Crow renders the policy into the `crow-review-pr` skill on every launch path — the copied `SKILL.md` that Claude reads, and the inlined prompt body that Cursor, Codex, OpenCode, Grok and Antigravity read — but the review agent invokes `gh pr review` itself. Crow never sees that call and cannot check the posted verdict against the policy it handed over. The flag configures a prompt, not a gate.
- **`--jira-status-*` patches per key.** Setting one leaves the other four alone — unlike the list flags.
- **Fields are checked against the resulting workspace.** `--host` on a GitHub workspace, or any `--jira-*` flag on a workspace whose task provider isn't Jira, is an error rather than a value that would be stored and never read. Set the provider in the same invocation and both apply. Clearing a stranded field is always allowed.
- **`--session-env` is one variable per entry.** The `/crow-workspace` setup script reads the map as one `KEY=VALUE` per line and splits each at the first `=`, so both delimiters are reserved: a newline in a key or value is rejected (it would smuggle in a second variable), and so is a `=` in a *key* (it would come back as a different variable). A `=` in a value is fine — the split takes only the first one. Keys additionally may not contain whitespace or control characters, since no shell could reference them. All enforced server-side, not just by the CLI.
- **`--session-env` values are not credentials.** Unlike a gateway header they are stored in plain `config.json` and are not stripped from the web Settings payload. Put tokens in a gateway header instead.
- **`--upload-session-logs` opts this workspace's session transcripts in to Corveil upload (CROW-1066/1070), reusing its AI gateway for both the upload URL and the credential** so you don't re-enter a Corveil key or host. It is the CLI twin of the Settings → Workspaces checkbox and is a normal workspace field, so a remote `set-config` can flip it too. There is **no** separate master switch: a ticked box plus a configured gateway is the whole opt-in. A workspace with no gateway uploads nothing — the destination is only ever the local-only gateway `baseURL`, never the browser-flippable `--corveil-host`. See [session-log-collector.md](session-log-collector.md#opt-in-and-controls-crow-1070).
- **`--pr-update-strategy` overrides the global setting for this workspace** (CROW-1544). A session belongs to the workspace its worktree is in. `crow workspace get` echoes `pr_update_strategy`, which is `null` when the workspace follows [`crow automation set --pr-update-strategy`](#crow-automation-get--set). See that section for what `rebase` and `merge` do.

  ```bash
  crow workspace edit --workspace Acme --pr-update-strategy merge
  crow workspace edit --workspace Acme --clear-pr-update-strategy
  ```
- **`cli` is derived, never set.** It follows `--provider` (`gh` / `glab`) on every write, so a stale value from an older config is repaired by any edit.
- There is no `--gateway` flag; see [Gateway Commands](#gateway-commands).

---

## Board & Workflow Commands

The CLI half of the actions the web Ticket Board and Reviews board expose as buttons — so a Manager agent or a shell script can drive the board without a browser.

Prerequisites differ by verb:

- `list-tickets` / `list-reviews` need a provider-configured tracker. Without one they return an empty board rather than failing. **No tmux required.**
- `refresh-tickets` needs a provider-configured tracker and errors without one. **No tmux required.**
- `work-on-issue`, `batch-work-on-issues`, `explore-issue`, `batch-explore-issues`, `start-review`, and `create-manager` spawn or drive sessions, so they need tmux on the daemon host.
- `quick-action` needs either the Crow desktop app or tmux on the daemon host.

### `crow list-tickets`

Print the Ticket Board payload verbatim: every assigned issue, per-status counts, the 24-hour done count, and whether a poll is in flight. Filter with `jq`.

```bash
crow list-tickets
crow list-tickets | jq '.issues[] | select(.project_status == "In Progress")'
crow list-tickets | jq -r '.issues[] | select(.linked_session_id == null) | .url'
crow list-tickets | jq '.issues | group_by(.parent_key) | map({epic: .[0].parent_key, tickets: map(.number)})'
```

Returns `{"issues": [...], "counts": {"Backlog": N, "Ready": N, "In Progress": N, "In Review": N, "Done": N, "All": N}, "done_last_24h": N, "loading": bool}`. Each issue carries `id`, `number`, `title`, `state`, `url`, `repo`, `provider`, `pr_number`, `pr_url`, `updated_at`, `project_status`, `labels`, `body`, `author`, `created_at`, `comments_count`, `pr_state`, `checks`, `linked_session_id` (`null` when no session is working it — the same field the web uses to decide whether to offer "Start Working"), `linked_session_is_explore` (`true` when that session was launched with Start Exploring / `crow:explore`), and the epic fields: `parent_key` (`org/repo#N` for a GitHub sub-issue's parent, the Jira `parent` key), `parent_summary`, `parent_url`, `parent_state` (the epic's own `open` or `closed`; GitHub only, `null` elsewhere), `parent_progress` (`{"done": N, "total": N}` over all of the epic's sub-issues; GitHub only), `sub_issues` (the ticket's own sub-issue progress, `null` without any), and `is_epic` (`true` when the ticket is labelled `epic` and has sub-issues).

### `crow list-reviews`

Print the Reviews board payload verbatim: PRs awaiting your review.

```bash
crow list-reviews
crow list-reviews | jq -r '.reviews[] | select(.review_session_id == null) | .url'
```

Returns `{"reviews": [...], "loading": bool, "loaded": bool, "unseen": N}`. `loaded` is `false` until a board poll has read the reviews since crowd started; until then an empty list means they aren't known yet. Each review carries `id`, `pr_number`, `title`, `url`, `repo`, `author`, `head_branch`, `base_branch`, `is_draft`, `requested_at`, `labels`, `provider`, and `review_session_id` (`null` when no review session exists yet).

### `crow refresh-tickets`

Re-poll the ticket provider now instead of waiting for the next automatic poll. Shells out to `gh` / `glab` / Jira across every configured repo, so it uses a 120s timeout.

```bash
crow refresh-tickets
```

Returns `{"ok": true}` after the poll completes, so a following `crow list-tickets` already sees the new snapshot. Two cases return `{"ok": true}` without polling at all: a refresh is already in flight, or the provider is rate-limited.

### `crow work-on-issue`

Start a session on a ticket, as the board's **Start Working** and an issue link in New do. crowd runs [`crow start-work`](#crow-start-work) for it, with no LLM and no Manager.

```bash
crow work-on-issue --url "https://github.com/corveil/crow/issues/817"
crow work-on-issue --url "https://github.com/corveil/crow/issues/817" --wait
crow work-on-issue --url "https://github.com/corveil/crow/issues/1802" --cascade --cascade-flags "--gate human"
crow work-on-issue --url "https://github.com/corveil/crow/issues/817" --agent codex --effort high --permission-mode auto
```

| Flag    | Required | Description         |
| ------- | -------- | ------------------- |
| `--url` | yes      | Ticket / issue URL  |
| `--wait` | no      | Answer when the setup has finished, and exit 1 if it failed or was already under way (up to 10 minutes) |
| `--cascade`, `--cascade-flags` | no | The ticket is an epic: start its [cascade session](automation.md#cascading-an-epic), as [`start-work`](#crow-start-work) does |
| `--agent`, `--model`, `--effort`, `--permission-mode` | no | [How the session's agent runs](#the-agent-a-session-starts-with) |

The URL must be an `http(s)` URL with no whitespace or control characters. The answer comes once the setup is under way: `{"ok": true, "route": "start-work", "url": "...", "explore": false, "status": "dispatched"}`, or `"status": "already_dispatching"` when the same URL is already being set up. What came of it goes to the [dispatch log](#crow-dispatch-log). With `--wait` the answer is the outcome:

```json
{"ok": true, "route": "start-work", "url": "https://github.com/corveil/crow/issues/817", "explore": false, "status": "ok", "session_id": "…", "session_name": "crow-817-fix-login"}
{"ok": false, "route": "start-work", "url": "https://github.com/acme/api/issues/5", "explore": false, "status": "error", "step": "resolve_workspace", "message": "No clone of acme/api …", "fallback_manager": {"id": "…", "name": "setup api-5"}}
```

A failure has either `fallback_manager`, the Manager [finishing the setup](automation.md#starting-from-a-ticket-link), or `no_fallback_reason`. When the ticket is already being set up, `--wait` has nothing to wait for: it answers `"ok": false, "status": "already_dispatching"` at once and exits 1.

### `crow explore-issue`

Start exploring a ticket, as the board's **Start Exploring** does. Same worktree and session as `work-on-issue`, but seeded with a read/explain-only prompt (no edits, no PR, no In Progress board move).

```bash
crow explore-issue --url "https://github.com/corveil/crow/issues/1149"
```

| Flag    | Required | Description         |
| ------- | -------- | ------------------- |
| `--url` | yes      | Ticket / issue URL  |

Same URL rules and answer as `work-on-issue`.

### `crow batch-work-on-issues`

Batch counterpart of `work-on-issue`: one `start-work` per URL, at most three at once.

```bash
crow batch-work-on-issues --url "https://github.com/o/r/issues/1" --url "https://github.com/o/r/issues/2"

gh issue list -R corveil/crow --json url --jq '.[].url' \
  | crow batch-work-on-issues --urls-file -
```

| Flag           | Required | Description                                                        |
| -------------- | -------- | ------------------------------------------------------------------ |
| `--url`        | one of   | Ticket / issue URL (repeatable)                                    |
| `--urls-file`  | one of   | Read newline-delimited URLs from a file; `-` reads stdin           |

URLs are sent in order: every `--url` first, then the file's lines (blank lines dropped). Malformed URLs are **not** rejected locally — the daemon drops them into `rejected` and starts the rest, so one bad ticket can't block the batch. Duplicates are deduped server-side.

Returns `{"ok": true, "sent": N, "rejected": ["..."], "results": [{"url": "...", "status": "dispatched"}]}`. Check `rejected` — a non-empty array is a partial success, not a failure.

### `crow batch-explore-issues`

Batch counterpart of `explore-issue`. Same flags and `rejected` contract as `batch-work-on-issues`.

```bash
crow batch-explore-issues --url "https://github.com/o/r/issues/1" --url "https://github.com/o/r/issues/2"
```

### `crow start-review`

Clone a pull request, scaffold the review skill, and spawn a review session — identical to the Reviews board's "Start Review" button. Uses a 120s timeout because it clones a repo.

```bash
crow start-review --url "https://github.com/corveil/crow/pull/842"
crow start-review --url "https://github.com/corveil/crow/pull/842" --runtime sdk
```

| Flag        | Required | Description        |
| ----------- | -------- | ------------------ |
| `--url`     | yes      | Pull request URL   |
| `--runtime` | no       | Where the review agent runs: `terminal` or `sdk`. Defaults to the runtime set for reviews (`crow agents set --review-runtime`) |
| `--agent`, `--model`, `--effort`, `--permission-mode` | no | [How the review's agent runs](#the-agent-a-session-starts-with) |

Unlike `work-on-issue`, the URL is only checked for non-emptiness. Returns `{"session_id": "..."}`.

**Your own PR is refused** ([crow#1916](https://github.com/corveil/crow/issues/1916)) unless a workspace lists its repo as a [self-review repo](automation.md#reviewing-your-own-prs): it exits non-zero with the reason, and creates no session, clone or `crow/reviewing` status. So is any PR in an unlisted repo whose author, or whose `gh` account, Crow can't read.

**`--runtime sdk`** ([crow#1635](https://github.com/corveil/crow/issues/1635)) runs the review on the [SDK runtime](agent-runtime.md#reviews): its agent loads only your user settings, never the clone's `.claude/` settings, `CLAUDE.md`, `.mcp.json`, subagents or commands, and gets Crow's hooks and allowlist from `crowd`. A Codex review on the SDK (crow#1875) loads none of the clone's `.codex/` (config, hooks, exec policies) or its `AGENTS.md`, even in a clone you once trusted, and Crow strips its `.agents/` (project skills, which Codex lists even untrusted); a PR's skills can come back only between `gh pr checkout` and the `crow review restrip` after it, and its approvals go to Codex's auto-reviewer in Auto ([ADR 0042](adr/0042-codex-on-the-sdk-runtime.md)). An OpenCode review on the SDK ([crow#2039](https://github.com/corveil/crow/issues/2039)) loads none of the clone's `opencode.json`, `.opencode/` or `AGENTS.md`, asks you before each command, and never falls back to a terminal ([OpenCode reviews](agent-runtime.md#opencode-reviews)). It is refused before anything is cloned while the SDK runtime is off ("The SDK runtime is off: crow agents set --sdk-runtime true"), when the review agent is none of Claude Code, Codex and OpenCode, or for Codex or OpenCode when this host can't start it on the SDK ("The SDK runtime can't start codex here: …"). Without `--runtime`, a review gets `sdk` only when the SDK runtime is on, `--review-runtime` is `sdk` and the review agent is Claude Code, or Codex or OpenCode where this host can start it; otherwise `terminal`. The `start-review` and `batch-start-review` RPCs take the same `runtime` param (one for the whole batch), and so does the MCP `start_review` tool.

### `crow start-preview`

Say what an issue or pull request link would start ([crow#1988](https://github.com/corveil/crow/issues/1988)). It reads the link and creates nothing: no session, clone or worktree. The web UI's [New](automation.md#new-one-box-that-starts-anything) calls it for the line under its box.

```bash
crow start-preview --url "https://github.com/corveil/crow/issues/1988"
crow start-preview --url "https://github.com/corveil/crow/pull/2012" | jq '{kind, mine, session}'
```

| Flag    | Required | Description |
| ------- | -------- | ----------- |
| `--url` | yes      | An issue or pull request URL, or a Jira key |

```json
{"url": "https://github.com/corveil/crow/issues/1988", "kind": "issue", "repo": "corveil/crow", "number": 1988, "title": "One New box that starts anything", "author": "octocat", "state": "open", "mine": null, "self_review": false, "workspace": "Corveil", "clones_repo": false, "session": null, "problem": null}
```

`kind` is `issue`, `pull_request` or `unsupported` (a merge request, say). `workspace` is where the session would be set up, and `clones_repo` whether the repo would be cloned there first. For a pull request, `mine` says whether the signed-in `gh` account wrote it (`null` when unreadable), and `self_review` whether its workspace [reviews your own](automation.md#reviewing-your-own-prs). `session` is the live session that already has the link (`id`, `name`, `kind`). `problem` says why it can't be started, or what couldn't be read. The start makes its own checks: this is a preview, not a promise.

### `crow start-options`

List the agents New offers, Claude Code, Codex, OpenCode, Grok Build and Antigravity, and what each takes ([crow#1988](https://github.com/corveil/crow/issues/1988)).

```bash
crow start-options
crow start-options | jq '.agents[] | {kind, models: [.models[].value], effort_levels}'
```

Returns `{"agents": [...], "defaults": {...}}`. Each agent has `kind`, `name`, `available` (its CLI is installed), the runtime a session of each kind would get (`work_runtime`, `manager_runtime`, `review_runtime`), `sdk_problem` (why this machine can't start it on the SDK runtime, or `null`), and its `models`, `effort_levels` and `permission_modes`. `manager_permission_modes` and `manager_permission_mode` are the modes a Manager on that agent takes and the one it starts in: OpenCode's have `auto` only while its Managers may [run without asking](agent-runtime.md#opencode-without-asking), and Grok Build's modes are `plan` and `default` only. The models are the ones a running session last reported; until one has, Claude Code lists `opus`, `sonnet` and `haiku`, and the others none. OpenCode's and Grok Build's `effort_levels` are empty: each of their models names its own. `defaults` has the `agent` and `permission_mode` that a `work`, `manager` and `review` session starts with.

#### The agent a session starts with

`start-work`, `work-on-issue`, `start-review` and `spawn-child` take these four flags; `new-session` and `create-manager` have their own `--agent` and take the other three (crow#1988). They are what New's agent control sends, and one left out keeps the default.

```bash
crow start-work --url "https://github.com/corveil/crow/issues/1988" --agent codex --effort high --permission-mode auto
crow start-review --url "https://github.com/corveil/crow/pull/2012" --agent claude-code --model opus
crow spawn-child --workspace Corveil --repo crow --task "Bump the SDK" --agent codex
```

| Flag                | Description |
| ------------------- | ----------- |
| `--agent`           | The agent kind, `claude-code` or `codex` say. Default: the one configured for that kind of session. `start-work`, `work-on-issue`, `start-review` and `spawn-child` refuse one they can't start here, with nothing created |
| `--model`           | A model the agent takes. It isn't checked until the agent starts |
| `--effort`          | One of the agent's `effort_levels` |
| `--permission-mode` | `plan`, `default`, `acceptEdits` or `auto`, where the agent has it |

A model, an effort and a mode need the [SDK runtime](agent-runtime.md). A session that would run its agent in a terminal refuses them, with nothing created, rather than drop them (`start-work` and `work-on-issue` at step `agent_options`, as for an agent they can't start, and no Manager opens). `crow set-agent-options` changes them later. Over MCP, `spawn_child` and `start_work` don't take them.

### `crow start-work`

Set up a work session for one ticket URL in `crowd`, with no LLM ([crow#1803](https://github.com/corveil/crow/issues/1803), part of [#1802](https://github.com/corveil/crow/issues/1802)). It does what `/crow-workspace <url>` does, as code: parse the GitHub, GitLab or Jira URL; find the workspace and clone (the workspace that claims the repo, else the one folder holding a clone of it or a worktree of one, else `defaults.managerWorkspace` among several); fetch the ticket, its comments, the default branch and any open PR; render the skill's prompt to `{devRoot}/.claude/prompts/crow-prompt-{session}.md`; and run the `crow-workspace` `setup.sh`. New, the board, Scratch, MCP and the label watchers [all run it](automation.md#starting-from-a-ticket-link).

```bash
crow start-work --url "https://github.com/corveil/crow/issues/1803"
crow start-work --url "https://github.com/corveil/crow/issues/1803" --explore --runtime sdk
crow start-work --url "https://acme.atlassian.net/browse/MAXX-6859" --unattended
crow start-work --url "https://github.com/corveil/crow/issues/1802" --cascade
crow start-work --url "https://github.com/corveil/crow/issues/1802" --cascade --cascade-flags "--gate auto --reviewer octocat"
```

| Flag            | Required | Description |
| --------------- | -------- | ----------- |
| `--url`         | yes      | Issue URL (GitHub, GitLab) or Jira browse URL / key. Pull and merge request URLs are refused |
| `--explore`     | no       | An exploration session: the explore prompt, `-explore` names, never the PR's branch |
| `--cascade`     | no       | The ticket is an epic: its [cascade session](automation.md#cascading-an-epic), with `-cascade` names, never a PR's branch, and only trusted comments, as with `--unattended`. Not with `--explore` |
| `--cascade-flags` | no     | What `/crow-cascade-epic` takes after the URL, in one string: `--gate human\|auto`, `--reviewer <login>`, `--wave <n>`, `--dry-run`, `--explore`, `--no-comment`. Needs `--cascade` |
| `--unattended`  | no       | Embed only comments from `OWNER`, `MEMBER` or `COLLABORATOR`, the ticket's (or PR's) author, and you; each other comment becomes a "withheld" line. GitLab and Jira embed none |
| `--runtime`     | no       | `terminal` or `sdk`, passed to `setup.sh` |
| `--agent`, `--model`, `--effort`, `--permission-mode` | no | [How the session's agent runs](#the-agent-a-session-starts-with) |

Names are deterministic. The slug is the title lowercased, accents folded, punctuation as word breaks, stopwords dropped, the first four words joined with `-`, capped at 40 characters on a word boundary. The session and worktree are `{repo}-{number}-{slug}` (Jira: `{repo}-{key}-{slug}`), the branch `feature/` plus that; an empty slug gives `{repo}-{number}`. With an open PR of the ticket's own, the PR's `headRefName` is the branch. A PR is the ticket's own when the code host says it closes the ticket (same repo, same number) or its branch names the issue number or Jira key; one that only mentions the number, or comes from a fork, is not used, even when it is the only one found. A worktree path that already exists is refused before `setup.sh` runs.

The output is `setup.sh`'s JSON plus `retries`, and the exit code is 1 on `status: error`:

```json
{"status": "ok", "session_id": "…", "terminal_id": "…", "runtime": "terminal", "worktree_path": "…", "branch": "feature/crow-1803-deterministic-start-work-crowd", "retries": []}
{"status": "error", "step": "resolve_workspace", "message": "No clone of acme/api in any workspace folder …", "partial": {}, "retries": []}
{"status": "error", "step": "git_worktree_add", "message": "…", "partial": {"session_id": "…", "workspace": "corveil"}, "retries": []}
```

A workspace folder leads to a clone in two ways ([crow#1861](https://github.com/corveil/crow/issues/1861)): it holds the clone (a folder with a `.git` directory), or it holds linked worktrees of a clone that sits anywhere else (folders with a `.git` file). For a worktree, `start-work` follows its `gitdir:` line and `commondir` back to the main clone, reads that clone's `origin`, and passes the clone's real path as `--repo-path`; the new worktree still goes in the workspace folder, `{devRoot}/{workspace}/{repo}-{number}-{slug}`. Within one workspace, a clone in the folder wins over one found through worktrees. The clone must sit under `devRoot`, as `crow add-worktree` requires of `repo_path`: one outside it is never used, and the `resolve_workspace` error names it before `setup.sh` runs. An unreadable worktree counts as the repo's when its clone's folder is named for the repo or its own name is Crow's `{repo}-{number}-…`. A worktree whose `.git` file can't be read, or whose clone is gone, is skipped, and when it is the only trace of the repo the error says so instead of asking for a second clone:

```json
{"status": "error", "step": "resolve_workspace", "message": "personal has worktrees of bmlt-enabled/yap (…/personal/yap-1660-…) whose clone …/bmlt-enabled/yap could not be read. Restore that clone (if it moved, run `git worktree repair <worktree>` from its new place); don't clone the repo again, which would split its worktrees across two clones.", "partial": {}, "retries": []}
```

**A GitHub repo with no clone here.** When no workspace folder leads to a clone by the repo's name, `start-work` does two more things, for GitHub tickets only and with no LLM. A repo that is already cloned costs no extra network call.

1. **It looks for the repo under an older name.** One GitHub query asks for the current name of every GitHub clone in the workspace folders. A clone whose `origin` turns out to be the ticket's repo, renamed or transferred, is used, by the rules above. Crow doesn't rewrite its `origin`: GitHub redirects the old name. If the lookup fails (network, auth), so does `start-work`, at `resolve_workspace` with a message that says so: a clone it couldn't identify might be the repo, and a second one would split its worktrees.
2. **Otherwise it clones the repo** into `{devRoot}/{workspace}/{repo}` with `gh repo clone`, when exactly one workspace claims it (its `alwaysInclude` or `autoReviewRepos`; an exact name in one and a glob in another count as two) and that is a GitHub workspace. The clone gets 5 minutes. It is made in `{workspace}/.crow-clones/` and moved into place only when complete, so a failed or interrupted one leaves nothing at the final path, and what is already there is never touched. Starts for the same repo wait for one clone.

The result then has `cloned_path`, on an error too when a later step failed:

```json
{"status": "ok", "session_id": "…", "worktree_path": "…", "branch": "…", "retries": [], "cloned_path": "…/personal/crumb-joomla"}
{"status": "error", "step": "clone_repo", "message": "Could not clone acme/api into …/acme/api: gh repo clone exited 1: …", "partial": {"workspace": "acme"}, "retries": []}
```

Both the `crowd-automation.log` line (`cloned <path>`) and `crow dispatch-log` show it. A repo whose name starts with a dot (`.github`) isn't cloned, because a workspace scan skips such folders. A fresh clone lacks local files such as `.env`.

In every other case with no clone, and for GitLab, the error says how to add one: clone it into a workspace folder, or, when it is already cloned elsewhere, add a worktree of that clone to a workspace folder.

The ticket, its comments, the default branch, the PR search and the clone's `git fetch origin` are read at once (GitLab's one after another, beside the fetch), so a slow network costs one wait, not one for each. `setup.sh` assigns the ticket and moves its board card while the agent starts, not before: each call gets 45 seconds, and they finish even if `setup.sh` or `crowd` goes away. A result with something to say about them has `warnings`, an array of sentences that name the log under `{devRoot}/.claude/logs/`: one failed, or they were still running 20 seconds after the launch. A dispatch's notification and its `crowd-automation.log` line carry them too:

```json
{"status": "ok", "session_id": "…", "runtime": "sdk", "worktree_path": "…", "branch": "…", "warnings": ["auto-assign failed (log: …/.claude/logs/housekeeping-crow-1803-….log)"], "retries": []}
```

`partial.session_id` is the session `setup.sh` created before it failed, and `partial.workspace` the workspace `start-work` resolved, once it got past that step (crow#1806). A dispatch that fails (New, the board, Scratch, MCP, a label) opens a Manager tagged with that workspace to finish the setup; `crow start-work` itself only prints the error. `/crow-workspace <url>` calls this verb and stops when it succeeds.

Steps of its own are `parse_url`, `parse_args`, `agent_options` (a model, effort or permission mode the session can't take, refused before anything is cloned or made), `resolve_workspace`, `clone_repo`, `fetch_ticket`, `resolve_names`, `write_prompt` and `setup` (no JSON from the script); the rest are `setup.sh`'s. Each known error is retried once and named in `retries`: `crow-1218-missing-worktree` (re-run with `--session-id`), `branch-checked-out` (the other worktree is clean and matches origin, so it is switched to a detached HEAD first), `partial-session` (resume with `--session-id` after `set_ticket`, `add_worktree` or `new_terminal`), `git-fetch` (a failed `git fetch origin` ran again; if that fails too, the `git_fetch` error's `message` ends with git's own error, with credentials removed from URLs), `new-session-reply-lost` (crowd didn't answer `new-session`; once it answered again, the same request key got the session the first request had created, or created it, crow#1935). When crowd stays unreachable, the `new_session` error's `message` has the `crow find-session --request-key` command that finds the session, and `partial.session_id` is set when crowd could still say which it is. A crowd or `crow` CLI from before request keys is never asked twice. Setups in one clone fetch one at a time. Jira tickets are read over its REST API with the credential from Settings → Automation, and only from the matched workspace's Jira site: a browse URL on any other host is refused. A GitLab URL binds a clone only when the clone's `origin` is on the URL's host, and `glab` is aimed at that host.

### `crow spawn-child`

Start a ticketless **child session** that owns one PR ([crow#1823](https://github.com/corveil/crow/issues/1823)). Crow's automation follows one PR per session, so when a session's work needs a second PR, its agent hands that PR to a child instead of opening it itself. See [Child sessions](automation.md#child-sessions) for what the child's PR gets.

```bash
crow spawn-child --repo crow --task "Split the settings migration into its own PR"
crow spawn-child --pr "https://github.com/corveil/crow/pull/1870"
crow spawn-child --parent 3f2c9a10-1111-4222-8333-444455556666 --repo crow --task "Bump the SDK" --base-branch release/2.4 --name sdk-bump
crow spawn-child --repo crow --task "Regenerate the fixtures" --no-notify
crow spawn-child --host "Mac mini" --workspace Corveil --repo crow --task "Bump the SDK"
```

| Flag            | Required | Description |
| --------------- | -------- | ----------- |
| `--repo`        | with `--task` | The workspace repo the child works in: its folder name or `owner/repo` |
| `--task`        | one of   | What the child should do; its first message |
| `--pr`          | one of   | An open GitHub pull request for the child to own |
| `--parent`      | no       | Parent session UUID. Default: `$CROW_SESSION_ID` |
| `--workspace`   | no       | Workspace name or UUID. Default: the parent's (its Manager tag, else the folder its primary worktree sits in); for `--pr`, the workspace that tracks the repo |
| `--name`        | no       | Session name, which no other session may have. Default: the worktree folder's |
| `--base-branch` | no       | With `--task`: the branch to start from, which must exist on `origin`. Default: the repo's default branch |
| `--no-notify`   | no       | Send the parent no [child notices](automation.md#child-notices) about this child. Default: notices on |
| `--host`        | no       | For a session with no parent: the machine it runs on, `this`, another machine's label or id, or `auto` (the `machines.picker` trial). Needs `--workspace`, `--repo` and `--task` |
| `--agent`, `--model`, `--effort`, `--permission-mode` | no | [How the child's agent runs](#the-agent-a-session-starts-with): Claude Code, Codex, OpenCode, Grok Build or Antigravity. Not with another machine as `--host` |

**`--task`** makes `{devRoot}/{workspace}/{repo}-{slug}` on `feature/{slug}`, the slug made from the task as `start-work` makes one from a title, with `-2`, `-3` … when the folder, the branch or the session name is taken. The repo must be cloned in the workspace folder; otherwise it is refused, naming the path it looked for. The PR the child opens is linked to it by its branch. The first message asks the child to write that PR's body itself, not with `gh pr create --fill`, giving the task (or a summary of it) and how it verified the change: with no ticket, the body is the PR's only why ([ADR 0039](adr/0039-a-thread-needs-no-ticket.md) rule 5).

**`--pr`** makes `{devRoot}/{workspace}/{repo}-pr-{number}-{slug}` on the PR's branch, tracking `origin`, and gives the child the PR as its `pr` link at creation (`pr_link_id`), with the URL as GitHub gives it, so `--pr` may be typed in any case and carry `/files` or a fragment. An existing local branch of that name is checked out as it is, never reset or deleted. Refused for a closed or merged PR, a PR from a fork, a PR in a repo no workspace clones, and a PR another live session already holds as its `pr` link. If the branch is checked out in one of the parent's worktrees other than its primary, the child **takes that worktree over**: the row moves to the child and the files stay where they are (`took_over_worktree: true`), and the answer's `warning` tells the parent to stop editing, committing or pushing there. When `--parent` names a session other than the one the command runs in (a Manager, or you accepting a [second-PR offer](#crow-pr-offer-list--crow-pr-offer-dismiss)), that session's agent never reads the answer, so the CLI sends `notify_takeover: true` and crowd tells the agent itself, as the Inbox's **Spawn a child** does (and as MCP `spawn_child` does for another session's parent); `parent_notice` says whether it was told. A branch checked out in the parent's primary worktree, or anywhere else, is refused, naming the path.

The child is a work session with no ticket and the parent as its `parent_session_id`. It runs Claude Code, or another agent with `--agent codex`, `--agent opencode` or `--agent grok`, on the [SDK runtime](agent-runtime.md), so the SDK runtime must be on for work sessions (`crow agents set --sdk-runtime true --work-runtime sdk`); otherwise it is refused, naming that setting. Unless you name them, it takes the parent's model and effort when both run the same agent. Its permission mode is the work sessions' default, but never `auto` unless the parent is in `auto` (it gets `plan` instead); a `--permission-mode` that would let it do more than its parent may is refused. Its worktree gets what `/crow-workspace` writes: the `Crow-Session` commit trailer and hook, `CROW_SESSION_ID`, and, when its agent starts, the gateway env and the trust seed. The first message is the task, or, for a PR, that the child owns PR #N, keeps it green and answers its reviews; both end with the rule: one session, one PR, and `crow spawn-child` for the next one.

**With no parent** (run outside a session, with no `--parent` and no `$CROW_SESSION_ID`), it starts a top-level ticketless session: name its `--workspace`. This is what the web UI's New calls for a request with a repo ([crow#1834](https://github.com/corveil/crow/issues/1834), [New](automation.md#new-one-box-that-starts-anything)). With no parent there is no cap and no permission ceiling: it starts in the work sessions' mode.

**`--host`** ([crow#1941](https://github.com/corveil/crow/issues/1941), behind the `machines.picker` [trial flag](trial-flags.md)) picks the machine a session with no parent runs on, as New's Host select does: `this`, another of your machines by its label or id (`crow machines list` shows them), or `auto`. It needs `--workspace`, `--repo` and `--task`, and is refused with `--parent` or `--pr`; run inside a session, `--host` doesn't make that session the parent. `this` starts it here, as without `--host`, and the answer adds `host` (`machine_uid`, `label`, `this_machine`, `automatic`). Another machine gets a ticketless `work` run through [Corveil dispatch](dispatch.md), pinned to it, on the workspace's own gateway: the workspace, the repo as `owner/repo` (as given, or read from the `origin` of its clone in the workspace folder here; refused when neither says) and the task as its prompt, which that machine starts with its own `spawn-child`, under its own defaults for the name and base branch (`--name` and `--base-branch` aren't sent). The answer is the run: `run_id`, `status`, `dispatched: true`, `base_url`, `workspace_name`, `repo`, `host` and a `warning`. That machine starts it only with the SDK runtime for work sessions on there, the repo tracked by its workspace, and a clone of the repo in that workspace's folder, which it doesn't advertise, so the `warning` says so, and names the `crow dispatch-status <run_id>` that shows whether the run was taken. For the same reason `auto` keeps the session on this machine without asking the gateway, and refuses, saying how to pick a machine by hand, when this machine can't take it (over 95% CPU, say). A machine that can't take it is refused with its reason, as `crow create-manager --host` refuses one; so is a task over 16 KB or with a control character other than a newline or tab. When Corveil doesn't answer the send, or a proxy in front of it answers 502 or 504, the error (code `-32010`) says the session may still be queued there. Every pick goes to the [pick log](dispatch.md#picking-the-machine). `--host` is refused with that trial off and over MCP, and another machine or `auto` is local-only on `/rpc`.

```json
{"run_id": "0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10", "status": "queued", "dispatched": true, "base_url": "https://corveil.example", "workspace_name": "Corveil", "repo": "corveil/crow", "host": {"machine_uid": "…", "label": "Mac mini", "this_machine": false, "automatic": false}, "warning": "Mac mini starts it only with the SDK runtime on for work sessions … crow dispatch-status 0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10 shows whether it was taken"}
```

A parent may have `defaults.maxLiveChildren` live children (5; [`crow defaults set --max-live-children`](#crow-defaults-set)). A sixth is refused with the list of live ones; a completed or archived child doesn't count, and neither does a session that only [records its parent](#session-lineage), such as a ticket a Manager started. A `--name` another session has is refused, and so is one that names the same prompt file (`.claude/prompts/crow-prompt-<name>.md`, with `/` and other characters as `-`, ignoring case), which the child's would overwrite. Every refusal is an error whose message says why, and means nothing was created. Most happen before anything is. The one that can't is the worktree's `.claude/settings.local.json`, written once the session exists (an existing file that isn't a JSON object, or a failed write): Crow then takes the session, its PR link and any taken-over worktree back, and the error names the file to fix.

```json
{"session_id": "…", "name": "crow-split-settings-migration-own", "worktree_path": "/Users/me/Dev/Corveil/crow-split-settings-migration-own", "branch": "feature/split-settings-migration-own", "workspace": "Corveil", "repo": "crow", "parent_session_id": "…", "permission_mode": "plan", "took_over_worktree": false, "agent_started": true}
{"session_id": "…", "name": "crow-pr-1870-fix-flaky-upload", "branch": "fix-flaky-upload", "pr_url": "https://github.com/corveil/crow/pull/1870", "pr_number": 1870, "pr_link_id": "…", "took_over_worktree": true, "agent_started": true, "…": "…"}
```

The child tells its parent when its run ends, when its PR merges or closes, and when it waits on a question or an approval: crowd types a [child notice](automation.md#child-notices) into the parent's conversation (`notify_parent: true` in the answer). `--no-notify` (`notify: false` on the RPC and the MCP tool) turns that off for this child.

When the session is created but its agent doesn't start, the answer says `agent_started: false` and its `warning` gives the `crow start-agent --session <id> --prompt-file <path>` that starts it. `prompt_path` is `null` when the prompt file couldn't be written; the warning then says to pass the brief with `--prompt`.

### `crow inbox dismiss`

Puts away an [Inbox](agent-runtime.md#the-inbox) card that is no session and has nothing to answer, as its **Dismiss** button does, in every browser.

```bash
crow inbox dismiss --kind merge_alert --id acme/api
crow inbox dismiss --kind failing_job --id 3f2c9a10-1111-4222-8333-444455556666
crow inbox dismiss --kind release --id acme/api@v0.6.0
```

| Flag     | Required | Description |
| -------- | -------- | ----------- |
| `--kind` | yes      | `merge_alert` (a repo whose merges cost more than usual), `failing_job`, or `release` (a record that can't be read) |
| `--id`   | yes      | The repo as `owner/name`, the job's UUID, or the release's id |

It hides what the card says now and nothing newer: another alert, a job that succeeded and then kept failing again, or another reason shows again. Nothing is fixed by it. `crow list-sessions` leaves a dismissed alert or job out of `merge_alerts` and `failing_jobs`, and marks a dismissed release `dismissed: true`. The answer is `{"kind", "id", "dismissed"}`; `dismissed` is `false` when there is no such card. To set a session aside, use [`crow snooze-session`](automation.md#snooze).

### `crow pr-offer list` / `crow pr-offer dismiss`

The **second PRs** Crow found and is offering a child session ([crow#1833](https://github.com/corveil/crow/issues/1833)). A work session's first PR is its `pr` link; a second PR it opens by hand has no link, so nothing watches it. Each poll of your open PRs looks for one (no extra `gh` calls) and offers it when it is open, not from a fork, held by no live session as its `pr` link, and tied to the session by at least one of: a primary `custom` link to it (`custom_link`), its branch checked out in one of the session's non-primary worktrees (`worktree`), or an `add-link --type pr` with its URL that was skipped because the session already has a PR (`add_link_skip`). A link captured from the agent's output alone doesn't count. See [Second PRs](automation.md#second-prs).

```bash
crow pr-offer list
crow pr-offer list --session 3f2c9a10-1111-4222-8333-444455556666
crow spawn-child --parent 3f2c9a10-1111-4222-8333-444455556666 --pr "https://github.com/corveil/crow/pull/1870"
crow pr-offer dismiss --session 3f2c9a10-1111-4222-8333-444455556666 --url "https://github.com/corveil/crow/pull/1870"
```

| Verb      | Flag        | Required | Description |
| --------- | ----------- | -------- | ----------- |
| `list`    | `--session` | no       | Only this session's offers. Default: every session's |
| `dismiss` | `--session` | yes      | The session the PR is offered to |
| `dismiss` | `--url`     | yes      | The PR's GitHub URL, in any case, with or without `/files` |

To accept an offer, run `crow spawn-child --parent <uuid> --pr <url>`: the child takes the PR (and the worktree its branch is checked out in), and the offer is gone. Run from anywhere but that session, the CLI sends `notify_takeover: true`, so its agent is told about a takeover as below. `dismiss` is **Not separate work**: the PR is never offered to that session again. `list` answers `{"offers": [{"session_id", "session_name", "url", "number", "repo", "branch", "reasons", "since", "headline"}]}`, oldest first. The same offers are on `crow list-sessions` and `crow get-session` rows as `pr_offers`, and on the web Inbox as **Second PR** cards with **Spawn a child** and **Not separate work**. **Spawn a child** calls the `spawn-child` RPC with `notify_takeover: true`: the parent's agent didn't run it, so when the child takes over one of its worktrees, crowd tells that agent to stop working there and answers `parent_notice`: `sent`, `queued` (an SDK agent that gets it once it can take a message) or `not_sent` (no running agent, or a usage-limited terminal agent). The card's dialog shows the answer's `warning` and says which. A PR whose branch is checked out in the parent's primary worktree is refused (`parent_primary`) with how to free it: switch that worktree back to the parent's own branch, then spawn again.

```json
{"offers": [{"session_id": "…", "session_name": "crow-1833-catch-second-pr", "url": "https://github.com/corveil/crow/pull/1870", "number": 1870, "repo": "corveil/crow", "branch": "fix-flaky-upload", "reasons": ["worktree"], "since": "2026-12-22T15:04:05Z", "headline": "PR #1870 in corveil/crow isn't watched. Give it its own session?"}]}
{"session_id": "…", "url": "https://github.com/corveil/crow/pull/1870", "dismissed": true, "already_dismissed": false, "withdrawn": 1}
```

### `crow dispatch-log`

List the recent starts from ticket links, newest first ([crow#1805](https://github.com/corveil/crow/issues/1805)). Every ticket URL that New, the board, `crow:auto` / `crow:explore`, Scratch or MCP [sends through `start-work`](automation.md#starting-from-a-ticket-link) lands here when it finishes. The web UI's Dispatch log page (**Log** on the Ticket board, `#/dispatch-log`) shows the same.

```bash
crow dispatch-log
crow dispatch-log --limit 20 | jq '.entries[] | select(.status == "error")'
```

| Flag      | Required | Description |
| --------- | -------- | ----------- |
| `--limit` | no       | At most this many entries (default all, up to 200) |

```json
{"capacity": 200,
 "entries": [{"id": "…", "at": "2026-12-20T18:00:00Z", "url": "https://github.com/corveil/crow/issues/1805", "origin": "crow:auto", "explore": false, "status": "ok", "session_id": "…", "session_name": "crow-1805-lock-primary-manager-deterministic", "step": null, "message": null, "fallback_session_id": null, "fallback_session_name": null, "no_fallback_reason": null, "cloned_path": null}]}
```

`origin` is `board` (New too), `scratch`, `mcp`, `crow:auto` or `crow:explore`. A failed entry has `step` and `message` (folded onto one line) and either the fallback Manager it was handed to ([#1806](https://github.com/corveil/crow/issues/1806)), `fallback_session_id` and `fallback_session_name`, or `no_fallback_reason`. `cloned_path` is the clone the dispatch made first, when the repo [had none](#crow-start-work). crowd keeps the last 200 entries in `~/.local/share/crow/dispatch-log.json`, so the log survives a restart.

### `crow review restrip`

Remove PR-supplied harness config from a review session's clone (CROW-1492). The review skill and the re-review prompt run it right after `gh pr checkout`, which restores the PR head's `.cursor/`, `.grok/`, `.agents/`, `.agent/`, `_agents/`, `_agent/`, `.gemini/`, `.muse/`, `.codex/`, `.mcp.json`, `.claude/settings.json` and `.claude/settings.local.json` into the live session (CROW-960).

```bash
crow review restrip --session "$CROW_SESSION_ID"
```

| Flag        | Required | Description                                  |
| ----------- | -------- | -------------------------------------------- |
| `--session` | yes      | Review session UUID (usually `$CROW_SESSION_ID`) |

The daemon removes the files, not the agent. Claude Code's sandbox blocks writes to `.claude/settings*.json`, so an `rm` the agent ran itself never removed them. It takes no path: the daemon uses the session's own clone and refuses anything that isn't a review session, or a clone that doesn't resolve to `{devRoot}/crow-reviews/{dir}` after symlinks and `..`. It removes files from the working tree only (never `git rm`), never deletes `.claude/` itself, and never follows a symlinked parent such as a committed `.claude` link out of the clone.

Returns `{"ok": true, "session_id": "...", "clone_path": "...", "removed": [...]}`. After removing, it checks every path again. If any is left, it exits non-zero with each path and the reason, and the review must stop.

### `crow review body-dir`

Make a private directory for one PR review's body (CROW-1543). The review skill writes the body to the printed `body_file`, then posts it with `crow review post`.

```bash
crow review body-dir --pr "https://github.com/corveil/crow/pull/1582" --session "$CROW_SESSION_ID"
```

| Flag        | Required | Description                                                     |
| ----------- | -------- | --------------------------------------------------------------- |
| `--pr`      | yes      | Pull request URL, `https://<host>/<owner>/<repo>/pull/<N>`       |
| `--session` | no       | Review session UUID, used in the directory name (usually `$CROW_SESSION_ID`) |

Returns `{"dir": "...", "body_file": ".../body.md", "target": "owner/repo#N"}`. The directory is created under `$TMPDIR` (or `/tmp`) with `mkdtemp`: mode 0700, a random suffix, named `crow-review-<owner>-<repo>-<N>-<session>.XXXXXX`. A `.crow-review-target` file inside records `owner/repo#N`, and that file, not the name, is what `crow review post` checks. Every session of the same user shares `$TMPDIR`, so a fixed body file let two overlapping reviews post each other's text. Runs locally; the daemon is not involved.

### `crow review post`

Check a review body against its PR and verdict, then post it with `gh pr review` (CROW-1543).

```bash
crow review post --pr "https://github.com/corveil/crow/pull/1582" --body-file "$TMPDIR/crow-review-corveil-crow-1582-<session>.AbC123/body.md" --request-changes
crow review post --pr "https://github.com/corveil/crow/pull/1582" --body-file "<body_file>" --approve --check-only
```

| Flag                                | Required | Description                                          |
| ----------------------------------- | -------- | ---------------------------------------------------- |
| `--pr`                              | yes      | Pull request URL                                     |
| `--body-file`                       | yes      | The `body_file` that `crow review body-dir` printed   |
| `--approve` / `--request-changes`   | one      | The verdict. There is no comment-only form           |
| `--check-only`                      | no       | Run every check and report, but don't post           |
| `--self-review`                     | no       | Your own PR in a self-review repo: post a comment review and set `crow/review` |
| `--head-sha`                        | with `--self-review` | The full SHA of the commit the review read |

It posts only when:

- the body file is `body.md` in a private directory owned by you, whose `.crow-review-target` names this PR (case-insensitive);
- the body has exactly one line starting `**Recommendation:** Approve` or `**Recommendation:** Request Changes`, and it matches the flag;
- the body has exactly one line `**PR:** owner/repo#N`, and it names this PR.

Then it runs `gh pr review <url> <flag> --body-file <file>` with the `gh` on `PATH` and removes the body directory. It returns `{"ok": true, "posted": true, "target": "...", "flag": "...", "gh_output": "...", "body_dir_removed": true}`. A refused body prints `crow: REFUSED to post: <why>` to stderr, exits 1, never calls `gh`, and is kept. If `gh` fails, the body is kept too. Each call is one `crow` invocation, so the review clone's bundled `Bash(crow *)` allow rule approves it in an unattended review. Runs locally; the daemon is not involved.

**`--self-review --head-sha <sha>`** (CROW-1766) is for a review of a PR the `gh` viewer wrote, which GitHub won't let take a verdict. It needs a repo that a workspace opts in with `--self-review-repo`.

```bash
crow review post --pr "https://github.com/dgershman/pndr/pull/365" --body-file "<body_file>" --approve --self-review --head-sha 0123456789abcdef0123456789abcdef01234567
```

It makes the three checks above, then refuses a repo no workspace opts in and a PR whose author isn't the `gh` viewer (`gh api user`, `gh pr view --json author`). Then it runs `gh pr review <url> --comment --body-file <file>`, removes the body directory, and sets the `crow/review` commit status on `--head-sha`: `success` for `--approve`, `failure` for `--request-changes`, with a description such as `Approve: 0 Red, 1 Yellow, 0 Green findings`. The status goes on the SHA the review read, never the PR's current head, so a commit pushed during the review gets no `crow/review` from it. It adds `"self_review": true`, `"event": "--comment"`, `"status_state"`, `"status_description"` and `"head_sha"` to the output. `--check-only` checks the body, the SHA and the opt-in without calling `gh`. This mode reads the opt-in from the daemon (`workspace-list`); a daemon it can't reach is a refusal. If the comment posts but the status call fails, it says so and exits 1: don't post again, set the status by hand.

### `crow review self-start`

Start a review of your own PR (CROW-1766): if this review is a self-review, set `crow/review` to `pending` on the commit it's about to read. The review skill runs it after `gh pr checkout` and `crow review restrip`, with `git rev-parse HEAD`.

```bash
crow review self-start --pr "https://github.com/dgershman/pndr/pull/365" --head-sha 0123456789abcdef0123456789abcdef01234567
```

| Flag         | Required | Description                                          |
| ------------ | -------- | ---------------------------------------------------- |
| `--pr`       | yes      | Pull request URL                                     |
| `--head-sha` | yes      | The full SHA of the commit the review will read      |

When a workspace opts the repo in and the `gh` viewer wrote the PR, it sets the status (`pending`, `Crow review in progress`) and returns `{"self_review": true, "target": "owner/repo#N", "head_sha": "...", "author": "...", "status_context": "crow/review", "status_state": "pending"}`. Post the review later with `crow review post --self-review --head-sha <the same SHA>`. Otherwise it sets nothing and returns `{"self_review": false, "own_pr": false, "target": "...", "reason": "..."}`. `"own_pr": false` means someone else wrote the PR, and the review posts with a verdict as usual. `"own_pr": true` means the viewer wrote it and self-review is off for the repo: the review skill stops there (crow#1916). If the daemon or `gh` can't answer, or the status can't be set, it prints the error and exits 1, and the review stops.

### `crow review line`

Write a review round's line into the PR body (crow#1816). The review skill runs it once the review posts, passing `--round`, `--baseline` and `--growth-note` exactly as Crow passed them to the review.

```bash
crow review line --pr "https://github.com/corveil/crow/pull/1582" --round 2 --baseline 120@1 --approve
```

| Flag                                              | Required | Description                                                        |
| ------------------------------------------------- | -------- | ------------------------------------------------------------------ |
| `--pr`                                            | yes      | Pull request URL                                                   |
| `--approve` / `--request-changes`                 | yes      | The round's verdict                                                |
| `--growth-note`                                   | no       | Adds "growth note" after the verdict: the diff has grown past the [threshold](automation.md#review-rounds-and-the-growth-note). Doesn't affect the verdict |
| `--round`                                         | no       | The round Crow passed to the review: a number |
| `--baseline`                                      | no       | The growth note's baseline Crow passed, `<lines>@<round>`           |
| `--agent`                                         | no       | The reviewing agent's name; from `CROW_AGENT_DISPLAY_NAME` / `CROW_AGENT_KIND` when omitted |

It reads the PR with `gh pr view --json body,additions,deletions,changedFiles`, replaces the line that starts with `<!-- crow:review-line -->` (or adds one at the end after a blank line), and saves the body with `gh pr edit --body-file` from a private temporary directory, changing nothing else. The line reads `**Crow review:** Codex · round 2 · diff 4 files, +150 −40 (round 1: 120 lines) · Request Changes`. Without `--round` it says "round n/a". It returns `{"ok": true, "target": "owner/repo#N", "line": "...", "changed": true}`, with `changed: false` when the body already had that line. It runs locally with the agent's own `gh`, no daemon. If `gh` can't read or save the PR (you may not edit someone else's PR), it prints the error and exits 1. Nothing reads the line back: crowd keeps the round count and the baseline itself, so an author who edits the line changes only what it shows.

### `crow create-manager`

Create an additional Manager session, named with the lowest unused `Manager N` (or `--name`). It is what the web UI's New does with **No repo** picked.

```bash
crow create-manager
crow create-manager --agent cursor
crow create-manager --workspace Corveil
crow create-manager --workspace Corveil --name "review crow-1078" --prompt-file "$TMPDIR/brief-$CROW_SESSION_ID.md"
crow create-manager --workspace Corveil --name "triage" --prompt "Run /crow-triage on the backlog"
cat brief.md | crow create-manager --workspace Corveil --prompt-file -
crow create-manager --workspace Corveil --runtime sdk --prompt "Run /crow-triage on the backlog"
crow create-manager --workspace Corveil --host auto --prompt "Run /crow-triage on the backlog"
crow create-manager --workspace Corveil --host "Mac mini" --prompt-file "$TMPDIR/brief-$CROW_SESSION_ID.md"
```

| Flag            | Required | Description                                                                  |
| --------------- | -------- | ---------------------------------------------------------------------------- |
| `--agent`       | no       | Coding agent kind (`claude-code`, `cursor`, `codex`, `opencode`, `antigravity`, `grok`, `muse`); default agent when omitted |
| `--workspace`   | no       | Workspace to tag the Manager with (name or UUID); when omitted, the calling Manager's workspace, then `defaults.managerWorkspace` |
| `--name`        | no       | Session name, with `rename-session`'s rules; the lowest unused `Manager N` when omitted |
| `--prompt`      | no       | First prompt for the new Manager, passed as argv on launch                   |
| `--prompt-file` | no       | Read the first prompt from a file (`-` for stdin). Not with `--prompt`       |
| `--runtime`     | no       | `terminal` or `sdk`; the configured runtime for new Managers when omitted (`crow agents set --manager-runtime`) |
| `--host`        | no       | The machine it runs on: `this`, another of your machines by id or label, or `auto` (the `machines.picker` trial flag) |
| `--model`, `--effort`, `--permission-mode` | no | [How the Manager's agent runs](#the-agent-a-session-starts-with), on the SDK runtime and this machine only |

Returns `{"session_id": "...", "name": "...", "workspace_id": "...", "workspace_name": "...", "agent_runtime": "terminal|sdk", "seeded": true|false}`, plus a `warning` when a prompt was given but did not ride the launch.

**Picking the machine (crow#1832).** With the `machines.picker` trial flag on, `--host` says where the Manager runs. `this` starts it here, as without `--host`, without asking the gateway. Another machine, by id or label, gets it through [Corveil dispatch](dispatch.md#picking-the-machine), pinned to it. `auto` picks the least-loaded machine that can take it: the candidates are this machine and every machine the workspace's gateway lists that is online and advertises the workspace and agent, scored weight × cores × (1 − CPU) × free memory. A machine over 95% CPU, with 5% or less memory free, set to Manual only, whose sample is more than 90 s old, or whose dispatch opt-in Corveil doesn't report (`dispatch_unconfirmed`) is passed over. A machine that stays up (`always_on`) beats one that doesn't whatever the score, and a tie goes to this machine. Automatic passes this machine over for an `--agent` that isn't installed here, since `create-manager` would start its default agent instead (you can still pick it by hand). When the workspace's gateway can't be asked, Automatic chooses among this machine alone and the reply's `warning` says so, and why. [`crow machines list --workspace`](#crow-machines-list) shows the scores.

- Another machine must take dispatch for the workspace (`crow machine dispatch enable` there) and needs a first message of up to 16 KB (Corveil's limit): `--prompt` or `--prompt-file`. It gets the message with each line break turned into a newline: a Windows line ending, a lone carriage return, or a Unicode line or paragraph separator (U+2028, U+2029). A message with any other control character (an escape sequence, say) is refused before anything is sent, since that machine's dispatch policy would refuse it. Without one, another machine can't take it: Automatic chooses among the rest (this machine, unless it is busy, low on memory or Manual only, when the error says so), and naming another machine is refused. It names and runs the Manager by its own defaults: `--name` and `--runtime` aren't sent, and a `warning` says so.
- Another machine named by hand that can't take the session is refused with its reason (`Mac mini can't take it: over 95% CPU`). One set to Manual only, with no fresh load sample, or whose dispatch opt-in Corveil doesn't report can still be picked by hand, and so can this machine however busy: it starts the session itself. Sent to a machine whose opt-in is unknown, the reply's `warning` says that nothing starts if it isn't opted in, and names the `crow dispatch-status` run to check. When Automatic finds no machine, the error lists each one and why it was skipped, and nothing is started.
- Sent to another machine, the reply is the dispatch's: `{"run_id": "...", "status": "queued", "dispatched": true, "base_url": "...", "workspace_name": "...", "host": {...}}`. `crow dispatch-status <run_id>` follows it. Started here, it is the usual reply plus `host`. `host` is `{"machine_uid", "label", "this_machine", "automatic"}`.
- When Corveil doesn't answer the send (a timeout or a dropped connection), or a proxy in front of it answers 502 or 504, the run may be queued all the same: the error, code `-32010`, says so and names the machine to check before you try again. A send that never left this machine (no connection, host not found) fails as usual.
- Every pick goes to the pick log ([`crow machines picks`](#crow-machines-picks)). `--host` is refused with the trial off, and over MCP. Another machine or `auto` is local-only: it spends the workspace gateway's Corveil key.

**On the SDK runtime (crow#1634).** `--runtime sdk` needs the SDK runtime on (`crow agents set --sdk-runtime true`) and Claude Code, or Codex or OpenCode where this host can start it on the SDK (crow#1875, crow#2039); an explicit `sdk` the Manager can't use is refused and no Manager is created. Without `--runtime`, a Claude Code Manager gets the `--manager-runtime` setting, and so does a Codex or OpenCode one where this host can start its agent. An OpenCode Manager starts in `default`, and `--permission-mode auto` is refused for it, unless you let OpenCode's Managers [run without asking](agent-runtime.md#opencode-without-asking). An extra Codex Manager gets the development root as a sandbox writable root, as a Claude one gets it as an extra directory. An SDK Manager has no terminal: its agent runs in an SDK runner and it opens in the web session view. Its prompt goes as its first message, so `seeded` means the runner acknowledged that message, and the call waits up to 40 seconds for it. A `warning` then points at the session view and `crow send --session <id>`, not at a terminal. See [docs/agent-runtime.md](agent-runtime.md#managers).

**Handing work to a new Manager (CROW-1474).** `--prompt` / `--prompt-file` use the same seeding path as `crow todo explore`: the text is written to a brief file and the agent launches with it as its first prompt, as argv, after the workspace brief. Nothing is pasted into the pane, so there is nothing to wait for and no `crow send` follow-up. `seeded` is `true` when the brief was written and the Manager's pane came up, and `false` when no prompt was given. Blank text and prompts over 64 KiB are refused. The prompt becomes a single argv string, and Linux caps one at 128 KiB, so put a long brief in a file and pass `--prompt "Read and follow the instructions in <path>"`. The 64 KiB cap covers only the caller's prompt. The workspace brief, including that workspace's `customInstructions`, is prepended to it in the same argv string, so a very large `customInstructions` plus a near-limit prompt can still overflow. `seeded` checks that the brief file was written and the pane came up, not that the agent started, so it would not catch that. `crow todo explore` has the same shape.

`--name` sets the name at creation. The rules are the ones `rename-session` applies: non-blank, at most 256 characters, no control characters. The name is not checked against existing sessions. Because the name is set before the agent launches, nothing is renamed afterwards. A Manager created with a name is not `Manager <N>`, so the Manager context's rename step leaves it alone.

**Every extra Manager has a workspace (CROW-1386).** Crow never guesses one. It is resolved, in order, from `--workspace`; then the context the Manager is created from — run inside a tagged Manager (`$CROW_SESSION_ID`), the new one takes that Manager's workspace; `crow todo explore` / `todo ticket` use the Scratch item's workspace; then `defaults.managerWorkspace`. If none of these names an existing workspace, the command fails with a message naming `--workspace` and `crow defaults set --manager-workspace`. A default naming a workspace that no longer exists counts as unset. With no workspaces configured at all, creating an extra Manager is refused. `--workspace none` is no longer accepted. Extra Managers created untagged before this keep running unchanged and show an **untagged** badge in the sidebar.

**Workspace tag (CROW-1382).** A tagged Manager:

- launches with its workspace's AI gateway, or with **no** gateway when that workspace has none (`ANTHROPIC_*` unset, like a work session there) — including after a reboot resume and an agent handoff. It never uses `managerGateway`, so a workspace without a gateway keeps its Managers out of every Corveil org too (CROW-1478). A tag whose workspace was removed also gets no gateway;
- ships its transcripts when the workspace has `--upload-session-logs` on, through that workspace's gateway. Each harness conversation is a separate upload keyed by its conversation id, so a resumed or `/clear`ed Manager ships its new conversation too. The primary Manager and pre-CROW-1386 untagged ones never ship;
- starts with a brief naming the workspace's provider, repos and `customInstructions`, so `/crow-diagnose` knows where to file.

`crow get-session` reports a tagged Manager as `workspace_match: "workspace"` with its `workspace_id`, and `gateway_set: false` / `gateway_base_url: null` when its workspace has no gateway (`workspace_name` is `null` when the workspace was removed); `list-sessions` carries `manager_workspace_id` / `manager_workspace_name`. The tag is set at creation only — there is no re-tag verb — and the primary Manager is never tagged.

`--agent` is used **as given**. `AgentKind` is an open `RawRepresentable` struct, so any non-empty string parses and an unrecognized kind is not rejected — a typo like `claude_code` stamps the Manager with a kind no agent is registered for (the terminal then launches with the registry's default agent, but the session record keeps the bogus kind). Only **omitting** `--agent` falls back to the configured Manager default. Same open-kind model as [`crow handoff-agent`](#crow-handoff-agent).

### `crow quick-action`

Dispatch a PR next-step into a session's managed agent terminal — identical to the PR badge buttons on a session card. The prompt is deterministic and shared with the auto-respond pipeline.

```bash
crow quick-action --session <uuid> --action fixChecks
```

| Flag        | Required | Description                                                                     |
| ----------- | -------- | ------------------------------------------------------------------------------- |
| `--session` | yes      | Session UUID                                                                    |
| `--action`  | yes      | `fixConflicts`, `addressChanges`, `fixChecks`, `mergePR`, or `reReview`         |
| `--head-sha` | no      | `mergePR` only: merge only if the PR's head is still this commit (full or 7+ hex) |
| `--via-agent` | no     | `mergePR` only: send the merge prompt to the agent instead of merging directly  |

Returns `{"dispatched": true, "action": "..."}` on success. A **skipped** dispatch is reported as `{"dispatched": false, "action": "...", "reason": "..."}` with a **zero** exit code — the RPC succeeded, the session just had no managed terminal, no ready surface, or no linked PR. Scripts must branch on `dispatched`, not the exit code. The exception is `mergePR` on a GitHub session, which answers with a `result`: branch on that ([below](#merge-pr-merges-through-the-daemon-github)).

Run inside a Crow session, `crow quick-action` passes `$CROW_SESSION_ID` as `from_session`, as `crow send` does: a dispatched action counts in the target's `attention` record as the session's, not as the operator's touch (crow#1812). A direct `mergePR` isn't counted.

`addressChanges`, `fixChecks`, and `fixConflicts` are refused on a **review** session (`reason: "a reviewer can't modify the branch under review — use Re-review instead"`); use `reReview` there.

#### Merge PR merges through the daemon (GitHub)

On a session whose code backend is GitHub, `mergePR` doesn't prompt the agent (CROW-1598). The daemon re-reads the PR and merges it itself, so it works with no agent terminal, with the agent exited to a shell, or with the agent at its usage limit, and it spends no agent turn.

```bash
crow quick-action --session <uuid> --action mergePR --head-sha 3f9c2e1a7b4d
```

The PR must be open, not a draft, `MERGEABLE` and approved (`reviewDecision: APPROVED`, or, in a repo that requires no review, an approving latest review, as on the board), with checks `SUCCESS` and merge state `CLEAN`. These are the auto-merge watcher's direct-merge gates without its `crow:merge` label and `Crow-Session` trailer gates, since the click is the request. The merge uses the repository's method (squash when allowed, otherwise merge, otherwise rebase), deletes the branch, and never passes `--admin`, so branch protection still decides. It is pinned with `gh pr merge --match-head-commit` to the full head it just read, after checking that head against `--head-sha` when given (the web sends the head its card showed). An abbreviated SHA of 7 or more hex characters matches as a prefix.

```json
{"action": "mergePR", "direct": true, "result": "refused", "gate": "head-changed",
 "reason": "PR #7 changed since you looked: …", "dispatched": false, "merged": false, "can_ask_agent": false}
```

| `result` | Meaning |
| --- | --- |
| `merged` | Merged; `method`, `pr_number`, and `agent_notified` (a running agent was told its branch is gone). `dispatched` is `true`. |
| `refused` | A gate failed; `gate` names it (`not-open`, `draft`, `head-changed`, `conflicting`, `mergeability-unknown`, `not-approved`, `checks-not-passing`, `not-clean`, `no-merge-method`, `in-progress`, …). Nothing changed. |
| `branch_updating` | The PR was `BEHIND` its base, so Crow ran `gh pr update-branch`. Merge again once checks pass. |
| `on_train` | The [merge train](merge-train.md#merge-pr) acts in the repo: the PR is on Ship and at the front, and the train merges it later. `dispatched` and `merged` are both `false`, because nothing has merged yet, but the click was accepted. |
| `merge_failed` | Reading the PR or `gh pr merge` failed; `reason` carries the error. A base branch that requires a merge queue lands here. |

When `can_ask_agent` is `true`, `--via-agent` sends the old merge prompt through the agent instead; the web offers this as **Ask agent to merge**. GitLab sessions keep the prompt path unchanged.

A merge shows on every client at once (CROW-1602). The daemon marks the session's PR merged (`is_merged: true`, `ready_to_merge: false`) before it answers, pushes `changed` to open clients, and starts a board refresh. A reload, a second tab or a phone opened right after the merge shows no **Merge PR**. A board poll that started before the merge can't put the open PR back: the merged status holds until a fetch confirms it, for up to five minutes. After that, a fetch that still reads the PR as open wins.

---

## Gateway Commands

An AI gateway is a base URL plus the auth headers sent with it. Agents launched into a workspace inherit them as `ANTHROPIC_BASE_URL` / `ANTHROPIC_CUSTOM_HEADERS`; the Manager session has its own gateway (`AppConfig.managerGateway`) rather than following a workspace's. Header values may be `op://…` 1Password references, resolved at launch so the secret never rests in `config.json` — see [Configuration](configuration.md#ai-gateway).

**Local-only.** These run over the Unix socket, which is local by construction. The same RPC methods are refused for remote `/rpc` web clients (`RPCWebSocketHandler.localOnlyDenial`), because gateway headers are credentials — reads included. A local browser can drive the equivalent controls at Settings → the workspace / Manager gateway editor.

Every subcommand takes exactly one target: `--manager`, or `--workspace` with a workspace name or UUID.

### `crow gateway get`

Show a gateway's base URL and header names. Header **values are blanked** unless `--reveal`, so the default output is safe to paste into a ticket.

```bash
crow gateway get --manager
crow gateway get --workspace Corveil --reveal
```

| Flag          | Required | Description                                          |
| ------------- | -------- | ---------------------------------------------------- |
| `--manager`   | one of   | Target the Manager AI gateway                        |
| `--workspace` | one of   | Target a workspace's gateway (name or UUID)          |
| `--reveal`    | no       | Print header values instead of blanking them         |

Returns `{"gateway_set": true, "base_url": "...", "headers": {...}, "codex_upstream": "off", "machine_key": "none"}`, plus `workspace_id` / `workspace_name` for a workspace target.

### `crow gateway set`

Set a gateway. `--base-url` and at least one `--header` are both required — a gateway needs both or neither, so a half-filled one is rejected rather than persisted.

A `--header` with a **blank value keeps the secret already stored** under that name. That is how to change a base URL without restating credentials:

```bash
crow gateway set --manager --base-url https://gw.example.com --header "X-Api-Key: sk-…"
crow gateway set --manager --base-url https://gw2.example.com --header "X-Api-Key:"
crow gateway set --workspace Corveil \
  --base-url https://gw.example.com \
  --header "X-Api-Key: op://Prod/Gateway/api_key" \
  --header "X-Tenant: acme"
```

A header value must not carry **literal surrounding quotes**. They are stored and transmitted verbatim, so the gateway sees them as part of the credential and rejects the request — which surfaces in the agent as a bare "API error" naming nothing. Quote the whole `Name: Value` pair in your shell, never inside it:

```bash
# ✅ the quotes are the shell's, and do not reach the header value
crow gateway set --workspace Corveil --base-url https://gw.example.com \
  --header "X-Api-Key: Bearer sk-…"

# ❌ rejected — the value would be stored as "Bearer sk-…" with the quotes
crow gateway set --workspace Corveil --base-url https://gw.example.com \
  --header 'X-Api-Key: "Bearer sk-…"'

# ❌ rejected — quoting the whole pair leaves a quote on the header name
crow gateway set --workspace Corveil --base-url https://gw.example.com \
  --header '"X-Api-Key: Bearer sk-…"'
```

Both write paths enforce this (the CLI and the Settings gateway editor). A value already stored this way still launches, but logs a redacted warning — see [configuration.md](configuration.md#secret-storage).

| Flag          | Required | Description                                          |
| ------------- | -------- | ---------------------------------------------------- |
| `--manager`   | one of   | Target the Manager AI gateway                        |
| `--workspace` | one of   | Target a workspace's gateway (name or UUID)          |
| `--base-url`  | yes      | Gateway base URL                                     |
| `--header`    | yes      | Header as `Name: Value` (repeatable)                 |
| `--codex-upstream` | no  | Route **Codex** through this gateway too: `auto` \| `chatgpt_codex` \| `openai_api` \| `off`. Omitted keeps the stored setting (default: not routed). Needs an `x-citadel-api-key` header — see [configuration.md](configuration.md#codex-sessions-opt-in) (CROW-1407) |

```bash
# Opt Codex in without restating the key (blank value keeps it):
crow gateway set --workspace corveil --base-url https://corveil.io \
  --header "x-citadel-api-key:" --codex-upstream auto
```

Returns `{"saved": true, "gateway_set": true, "codex_upstream": "…"}`. `crow gateway get` reports `codex_upstream` too (`off` when Codex is not routed); it is not a secret, so it is never blanked.

A workspace's [machine key](#crow-gateway-machine-key-set) is kept while the base URL stays the same. A new base URL removes it, and the answer then has `"machine_key_removed": true` and a warning.

### `crow gateway clear`

Remove a gateway, and its machine key with it. Agents launched afterwards fall back to vanilla Anthropic (the env vars are explicitly unset, so a global `~/.zshrc` export cannot leak in).

```bash
crow gateway clear --manager
crow gateway clear --workspace Corveil
```

| Flag          | Required | Description                                 |
| ------------- | -------- | ------------------------------------------- |
| `--manager`   | one of   | Target the Manager AI gateway               |
| `--workspace` | one of   | Target a workspace's gateway (name or UUID) |

### `crow gateway machine-key set`

Set or replace the Corveil machine key `crowd` sends on the dispatch calls in place of the gateway key. What it may do, and how to create, replace and revoke one, is in [Dispatch](dispatch.md#the-key-it-uses). No agent gets it, and no command prints it: `crow gateway get` shows `machine_key` as `none`, `set`, `op_reference` or `unusable` (a hand-edited value), also with `--reveal`.

```bash
crow gateway machine-key set --workspace Corveil            # asks for the key, without showing it
printf '%s' "$KEY" | crow gateway machine-key set --workspace Corveil --stdin
crow gateway machine-key set --workspace Corveil --workspace Acme \
  --op-reference "op://Private/Crow machine key/credential"
```

| Flag             | Required | Description                                                       |
| ---------------- | -------- | ----------------------------------------------------------------- |
| `--workspace`    | yes      | Workspace name or UUID (repeatable). All are changed, or none     |
| `--stdin`        | no       | Read the key from stdin instead of asking                         |
| `--op-reference` | no       | Store an `op://` reference, read when the key is needed           |

There is no flag for the key itself: it would be in your shell history and in `ps`. A workspace needs a Corveil gateway first. Returns `{"saved": true, "machine_key": "set", "workspaces": ["Corveil"], "warnings": []}`. A warning names a workspace where dispatch is still without one.

### `crow gateway machine-key confirm-org`

Say which Corveil org a workspace's gateway belongs to, by its id. Needed once for a gateway that Connect didn't make: Crow can't ask Corveil whose a plain gateway key is, and work from one org must never run in another's workspace. Until then dispatch takes and sends nothing there. `crow machine doctor --workspace NAME` names the org the machine key is of. Confirm it only if the workspace's own gateway key is from that org too.

```bash
crow machine doctor --workspace Corveil
crow gateway machine-key confirm-org --workspace Corveil --org 3f2b8c1e-0000-4000-8000-00000000000a
```

```json
{"saved": true, "machine_key": "set", "machine_key_org": "3f2b8c1e-0000-4000-8000-00000000000a",
 "workspaces": ["Corveil"], "warnings": []}
```

A new machine key keeps the confirmation and is checked against it. Changing the gateway's key or base URL removes it. An org other than the one Connect made the gateway for is refused.

### `crow gateway machine-key clear`

Remove the machine key from this machine. Dispatch uses the gateway key again. This doesn't revoke the key: do that in Corveil.

```bash
crow gateway machine-key clear --workspace Corveil
```

| Flag          | Required | Description                         |
| ------------- | -------- | ----------------------------------- |
| `--workspace` | yes      | Workspace name or UUID (repeatable) |

Returns `{"saved": true, "gateway_set": false}`.

---

## Secrets Commands

### `crow web-password status | set | clear`

Manage the password that gates the `crowd` web UI for non-loopback clients. It is stored as a PBKDF2-HMAC-SHA256 hash (210,000 iterations, random per-password salt); the plaintext is never persisted and never leaves the local socket. **Local-only**, like the gateway commands.

```bash
crow web-password status
crow web-password set                              # prompts twice, echo off
printf '%s' "$PW" | crow web-password set --stdin  # for scripts
crow web-password clear
```

| Flag       | Applies to | Description                                  |
| ---------- | ---------- | -------------------------------------------- |
| `--stdin`  | set        | Read the password from stdin instead of prompting |

There is deliberately **no `--password` flag** — a plaintext password in `argv` lands in shell history and is visible to any local `ps`. Changing the password does not require the old one; the local-only gate is the control, matching the web UI. Clearing it turns remote web access off: until a password is set again, `crowd` refuses every new web request that doesn't come from its own machine. A remote tab that is already connected keeps its connection until it drops; restart `crowd` to end it now. `/mcp` takes a bearer token instead of the password, so it isn't affected.

`status` returns `{"password_set": true, "iterations": 210000}` — never the hash or salt. `set` / `clear` return `{"saved": true, "password_set": <bool>}`.

---

## Session-Log Sync Commands

The multi-harness session-log collector (CROW-1056) uploads each opted-in workspace's coding-session transcripts to Corveil as session artifacts. It is **opt-in and OFF by default**. Since CROW-1070 the opt-in, the upload destination and the credential are all **per-workspace**: a workspace uploads iff its `--upload-session-logs` flag / Settings → Workspaces checkbox is on **and** it has an AI gateway, whose `baseURL` + `x-citadel-api-key` the upload reuses (so no second key or host, and no AWS credentials on this machine — the server performs the object-storage upload).

These `crow logsync` verbs tune only **global collector behavior** — ledger retention, the quiet period before a transcript is captured, and the per-upload size cap. They carry no credential, so — unlike `gateway` / `web-password` — they are **not** local-only and back the web Settings → General → **Session logs** section too.

> **To opt a workspace in**, use [`crow workspace edit --workspace NAME --upload-session-logs true`](#workspace-commands) (or the Settings → Workspaces checkbox) and give the workspace an AI gateway with [`crow gateway set`](#gateways--secrets). There is no `crow logsync` flag that opts a workspace in.

### `crow logsync get`

```bash
crow logsync get
```

Returns the behavior knobs: `retention_days`, `quiet_period_minutes`, `max_upload_bytes`, and `configured` (whether a `logSync` block exists at all).

### `crow logsync set`

PATCH — only the flags you pass change; at least one is required.

```bash
crow logsync set --retention-days 90
crow logsync set --quiet-period-minutes 15 --max-upload-bytes 4000000
```

| Flag | Description |
| --- | --- |
| `--retention-days N` | Local upload-ledger retention (0 = forever, default 30) |
| `--quiet-period-minutes N` | Wait this long after a session's last activity before uploading (default 30) |
| `--max-upload-bytes N` | Per-transcript upload cap, after gzip (default 8388608) |

Claude Code, Codex, Grok Build, Cursor, OpenCode, and Muse Code transcripts are collected today (CROW-1089 / CROW-1098 / CROW-1095 / CROW-1096 / CROW-1106): Claude's and Grok's logs are partitioned by working directory (Grok URL-encodes the cwd into its `~/.grok/sessions` directory name), while Codex's globally-stored `~/.codex/sessions` rollouts, Cursor's globally-stored `~/.cursor/chats` stores, and Muse's globally-stored `~/.local/share/muse/sessions` journals are attributed by the `cwd` each records (Codex in its rollout head, Cursor in the sibling `meta.json`, Muse in its line-1 `runtime.session.metadata` record's `payload.record.workspace_root`), and OpenCode's SQLite databases (`~/.local/share/opencode/opencode.db`, and Crow's own `~/.local/share/crow/opencode/crow.db`) are attributed by each session row's `directory` column and reassembled from its message and part rows, [OpenCode 1's tables or OpenCode 2's](session-log-collector.md#opencodes-databases). Other harnesses are wired as their on-disk log locations are confirmed. Changes are live — the collector re-reads config each tick, so they apply within a few minutes with no restart.

---

## Session Backfill Commands

The **historical session backfill** (CROW-1075) captures the coding-session transcripts already on disk — sessions that predate the live upload path or were reaped from Crow's store — and uploads them as **real, fully-linked** Corveil session artifacts, reconstructing the workspace / repo / ticket a live run would have carried. The live collector is session-centric (it walks Crow's store); this is the one-time reconciliation of the on-disk backlog. Claude Code, Codex, Grok Build, Cursor, OpenCode, and Muse Code are wired (CROW-1089 / CROW-1098 / CROW-1095 / CROW-1096 / CROW-1106): Claude's and Grok's logs are partitioned by working directory (Grok decodes the cwd from its URL-encoded `~/.grok/sessions` directory name), Codex records the real `cwd` in each `~/.codex/sessions` rollout, Cursor records it in the sibling `meta.json` of each `~/.cursor/chats` store, OpenCode records the `directory` on each session row in its SQLite databases (`~/.local/share/opencode/opencode.db`, and Crow's own `~/.local/share/crow/opencode/crow.db`), and Muse records it on each `~/.local/share/muse/sessions` journal's line-1 `runtime.session.metadata` record, so all reconstruct reliably (OpenCode and Muse child/subagent sessions are excluded). ⚠️ Muse's `workspace_root` key is unverified against a live install (Meta-auth-gated, CROW-1099) — a journal with no readable cwd reconstructs as a low-confidence orphan, never misattributed.

It reuses the live upload path, so it inherits its guarantees: the destination + credential come only from the named workspace's **local-only** AI gateway (never a browser-writable field), no AWS credentials touch this machine, and every upload is **idempotent** (a local ledger + the server's write-once 409). It is always **user-initiated** — never automatic or unbounded.

### `crow backfill scan`

```bash
crow backfill scan
crow backfill scan --output ~/backfill-rows.json
jq '.sessions[] | select(.confidence == "high" and .upload_status == "new") | .uid' "$(crow backfill scan | jq -r .rows_file)"
```

Reconciles every on-disk Claude transcript (`~/.claude/projects/**/*.jsonl`), Codex rollout (`~/.codex/sessions/**/rollout-*.jsonl`), and Cursor store (`~/.cursor/chats/**/store.db`) against the upload ledger and writes the reconstructed rows plus a `summary` to a **rows file** — `{"sessions":[…],"summary":{…}}`, mode `0600` — at `--output <path>`, or by default a new `crow-backfill-scan-<timestamp>.json` under `$TMPDIR`. Stdout is only `{"summary":{…},"rows_file":"<path>","row_count":N}`, and stderr names the file, so a large history can't overflow the 1 MiB socket reply (CROW-1462, #1378). Filter the rows with `jq`. Disk- and git-only (no provider calls), so it stays fast over hundreds of sessions. Each row carries its `harness` (`claude`/`codex`/`cursor`), the recovered `workspace` / `repo_name` / `owner_repo` / `ticket_number`, a `confidence` tier, and its ledger `upload_status`:

| Confidence | Meaning |
| --- | --- |
| `high` | Repo resolved **and** a ticket number recovered — uploads with a validated ticket link |
| `medium` | Repo recovered but no ticket — uploads repo-only |
| `low` | Neither workspace nor repo matched (a true orphan) — uploads attributed but unlinked, only if selected |

Ticket links are **validated at upload, not here** — a reconstructed `(repo, number)` becomes a REFERENCE only when the provider (`gh`/`glab`) confirms it exists.

### `crow backfill upload`

```bash
crow backfill upload --workspace RadiusMethod --session <uid> --session <uid>
crow backfill upload --workspace RadiusMethod --all-high-confidence
crow backfill upload --workspace RadiusMethod --all
```

Uploads a chosen set through the live path, idempotently and serially. `--workspace` names the workspace whose gateway supplies the upload destination and credential (it must have a gateway configured). Choose sessions in exactly one way:

| Flag | Description |
| --- | --- |
| `--session <uid>` | A session UID to upload (repeatable; Claude Code, Codex, Grok Build, Cursor, OpenCode, or Muse Code — UIDs come from `crow backfill scan`) |
| `--all-high-confidence` | Every not-yet-uploaded **high-confidence** session in this workspace |
| `--all` | Every not-yet-uploaded session in this workspace |
| `--allow-orphans` | Also upload selected rows no repo could be attributed to (`low` confidence) |
| `--allow-manager-transcripts` | Also upload selected Manager transcripts (workspace `.crow`) under this workspace's gateway |

Orphans and Manager transcripts are **refused by default** (CROW-1382), whichever selection picked them: neither belongs to the workspace whose gateway would carry it. They come back as `skipped` with a `reason`. A Manager tagged with a workspace ships its own transcripts through that workspace as it runs.

Returns a per-session `results` list (each `uploaded` / `already` / `skipped` / `failed`, whether it was `linked` to a validated ticket, and a `reason` for a skip/failure) and a roll-up `summary`. Re-running never duplicates — a slot the ledger records as uploaded is skipped.

---

## MCP Commands

Crow serves an MCP surface so agent clients that speak MCP — Cowork, a Grok bot, Claude's connectors — can read the board without a Crow-launched session. Eleven read tools over twelve read RPCs, plus fourteen writes. `list_pages` and `get_page` (scope `sessions:read`) list the decision pages and what waits on each. The writes: `add_todo` (scope `todos:write`) adds a Scratch item and nothing else; `set_session_status` (scope `sessions:status`) sets a work session to `active`, `paused` or `inReview`, optionally moving its ticket to In Review, and refuses `completed`, `archived` and Manager sessions; `retry_auto_merge` (same scope) does what `crow retry-auto-merge` does for a session `list_stuck_sessions` reports as `auto_merge_stuck`; `set_merge_setting` (scope `sessions:merge`) is [`crow set-autonomy`](#the-merge-setting-crow-merge-gate-crow-set-autonomy-crow-mark-wip) and so answers a `merge_ask`; `send_prompt`, `answer_question`, `approve_request` and `interrupt_session` (scope `sessions:prompt`) reach a running session's agent, behind crowd's MCP write guards (a remote marker, an audit line, rate limits, the session's opt-out and an agent-in-pane check, or an attached runner for an SDK session); and `create_manager`, `start_work`, `start_review`, `explore_todo`, `ticket_todo` and `spawn_child` (scope `sessions:spawn`) start a new agent, behind the same guards. `start_work` and `start_review` also have a URL rule (only issues and pull requests in repositories a workspace tracks, rebuilt from their parts); `explore_todo` and `ticket_todo` take a Scratch item's id and are Explore and Ticket on it. `spawn_child` is [`crow spawn-child`](#crow-spawn-child). `get_session_activity` reads agent transcripts and needs `transcripts:read`, which no other scope implies. There is no session deletion, no completing or archiving, and no config access. See [MCP](mcp.md) for client setup and the full tool list.

Not sure which to use? `crow mcp connect` lists every case with its URL, config snippet and setup prompt.

There are two transports, with two different trust models:

| Transport | Verb / endpoint | Credential | For |
| --- | --- | --- | --- |
| stdio | `crow mcp serve` | none — the 0600 Unix socket is the boundary | a local client on this machine |
| HTTP | `POST /mcp` | `Authorization: Bearer <token>` | an off-box client |
| HTTP + OAuth | `POST /mcp` | an OAuth access token from `/oauth/token` | Claude's connectors (web, Desktop, mobile) |

OAuth clients are approved on a consent page that requires the web password, not through a verb; see [MCP → Claude connectors](mcp.md#claude-connectors-desktop-mobile-web). The `token list` and `token revoke` verbs below cover their grants too.

### `crow mcp serve`

Speaks MCP on stdin/stdout, forwarding each tool call to the running `crowd` over its Unix socket. Point a local MCP client at it:

```bash
crow mcp serve
crow mcp serve --scope board:read          # narrow the served tools
crow mcp serve --scope sessions:read --scope transcripts:read --scope sessions:prompt   # sessions:prompt only when named
crow mcp serve --scope sessions:read --scope sessions:spawn                             # so is sessions:spawn
```

```json
{"mcpServers": {"crow": {"command": "crow", "args": ["mcp", "serve"]}}}
```

| Flag      | Required | Description                                                    |
| --------- | -------- | -------------------------------------------------------------- |
| `--scope` | no       | Serve these scopes' tools (repeatable). Defaults to every scope but `sessions:prompt`, `sessions:spawn` and `sessions:merge`, `todos:write` and `sessions:status` included. Those three are served only when named. |

No token is needed: a caller that can run this could already run every other `crow` verb, so a token would gate nothing. Unlike every other verb, **stdout carries framed JSON-RPC** rather than one JSON object — it is a transport, not a query. Diagnostics go to stderr.

### `crow mcp connect`

Where a client should connect (CROW-1705). Prints one JSON object whose `cases` list every way to connect, each with `ready` and what is `missing` (`token`, `public_url`, `web_password`), a copyable `snippet`, and (except the connector) a `prompt` to paste into a coding agent. Settings → Web access → **Connect an MCP client** shows the same data. **Local-only** on `/rpc`, beside the token verbs whose count it reports.

```bash
crow mcp connect
crow mcp connect | jq '.cases[] | select(.id=="local_http") | .url'          # http://127.0.0.1:<bound port>/mcp
crow mcp connect | jq '.cases[] | select(.id=="local_stdio") | {ready, missing}'
crow mcp connect | jq -r '.cases[] | select(.id=="remote_token") | .prompt'  # paste into the agent you are connecting
```

| `id` | Client | Address |
| --- | --- | --- |
| `local_stdio` | this machine, can launch a command | `crow mcp serve`, no URL or token; always ready |
| `local_http` | this machine, HTTP only | `http://127.0.0.1:<port>/mcp` with the port `crowd` bound, plus a token |
| `remote_token` | another device | `<base>/mcp` plus `Authorization: Bearer <token>` |
| `claude_connector` | Claude web, Desktop, mobile | `<base>/mcp` over OAuth; needs the web password and an `https` base |

`<base>` is, in order, the `publicURL` setting (`base_source: "setting"`), the last origin seen on an authorized request through a trusted proxy, a loopback peer sending `X-Forwarded-Host` (`"seen"`, in memory until `crowd` restarts), or `<your-public-url>` (`"placeholder"`). Crow never runs `tailscale` or any other proxy CLI to find it.

Returns `{"http": {"host": "127.0.0.1", "port": 8787}, "public_url": null, "seen_origin": null, "web_password_set": false, "active_tokens": 0, "base": "<your-public-url>", "base_source": "placeholder", "docs_url": "...", "cases": [...]}`. `active_tokens` counts minted, unexpired tokens; OAuth access tokens don't count.

### `crow mcp public-url set`

Record the `https` origin your proxy serves Crow at, so the remote cases above name a real URL. An origin only: no path, query or fragment, since Crow appends `/mcp` itself. A trailing `/` and port `443` are dropped. `set-config` and Settings → Web access validate the same way.

```bash
crow mcp public-url set https://crow.example.ts.net
crow mcp public-url set https://crow.example.ts.net:8443   # e.g. a Funnel port
crow mcp public-url clear
```

Returns `{"saved": true, "public_url": "https://crow.example.ts.net"}` (`null` after `clear`). Read it back with `crow mcp connect | jq .public_url`.

### `crow mcp token mint`

Mint a scoped bearer token for the remote `POST /mcp` endpoint. **Local-only**, like the gateway and web-password commands — a remote peer must not be able to issue itself the credential that gates remote access.

```bash
crow mcp token mint --name grok-bot --scope board:read
crow mcp token mint --name cowork --scope sessions:read --scope board:read --expires-in 30d
crow mcp token mint --name ci --scope board:read --no-expiry
crow mcp token mint --name capture-bot --scope todos:read --scope todos:write   # may add Scratch items
crow mcp token mint --name pager --scope transcripts:read --scope sessions:prompt --expires-in 7d   # may prompt agents; must expire
crow mcp token mint --name board-tidy --scope sessions:read --scope sessions:status   # may park sessions or send them to review
crow mcp token mint --name starter --scope sessions:read --scope sessions:spawn --expires-in 7d     # may start agents; must expire
```

| Flag           | Required | Description                                                          |
| -------------- | -------- | -------------------------------------------------------------------- |
| `--name`       | yes      | A label for the token, e.g. `grok-bot`                                |
| `--scope`      | yes      | `sessions:read`, `board:read`, `todos:read`, `todos:write`, `transcripts:read`, `sessions:prompt`, `sessions:status`, `sessions:spawn` or `sessions:merge` (repeatable; at least one). `todos:write`, `sessions:prompt`, `sessions:status`, `sessions:spawn` and `sessions:merge` are the write scopes. |
| `--expires-in` | no       | Lifetime: `30s`, `45m`, `12h`, `90d`, `2w`. Defaults to `90d`.        |
| `--no-expiry`  | no       | Mint a token that never expires (mutually exclusive with the above). Refused with `sessions:prompt`, `sessions:spawn` or `sessions:merge`: a token that reaches an agent, or can lead to a merge, must expire. |

The token is printed **once** and stored only as a SHA-256 hash, so it cannot be recovered — losing it means minting another and revoking the old one. A bare `--expires-in 90` is rejected rather than guessed: seconds and days differ by seven orders of magnitude in what a leaked token buys.

Returns `{"saved": true, "token": "crow_mcp_…", "warning": "...", "record": {...}}`.

### `crow mcp token list`

List minted tokens and OAuth grants — names, prefixes, scopes and expiry, never the tokens themselves.

```bash
crow mcp token list
```

Returns `{"tokens": [{"id": "...", "name": "...", "prefix": "...", "scopes": [...], "created_at": "...", "expires_at": "...", "expired": false}], "count": 1, "grants": [...], "grant_count": 1}`.

Each grant is an app connected with OAuth, such as Claude: `{"id": "...", "kind": "oauth", "client_name": "Claude", "client_id": "crow_mcpc_…", "redirect_uris": ["https://claude.ai/api/mcp/auth_callback"], "scopes": [...], "created_at": "...", "last_refreshed_at": "...", "refresh_expires_at": "...", "expired": false, "active_access_tokens": 1}`. A grant's access tokens rotate hourly, so they are counted rather than listed.

### `crow mcp token revoke`

Revoke a token or an OAuth grant. Takes exactly one of `--id` or `--name`; an ambiguous name is refused rather than guessed, since deleting the wrong credential is not something to be helpful about. Revoking a grant removes its refresh token and every access token issued under it, so the app is refused on its next request.

```bash
crow mcp token revoke --name grok-bot
crow mcp token revoke --id 7F3A1C22-0B4E-4E51-9E2A-2C9F4E6D1A80
crow mcp token revoke --name Claude          # an OAuth grant, by client name
```

| Flag     | Required | Description                                                     |
| -------- | -------- | --------------------------------------------------------------- |
| `--id`   | one of   | Token or grant UUID, from `crow mcp token list`                 |
| `--name` | one of   | Token name or grant client name, when only one carries it       |

Returns `{"revoked": true, "kind": "token", "id": "...", "name": "...", "remaining": 0, "remaining_grants": 0}` (`kind` is `oauth` for a grant).

---

## Not Exposed on the CLI

The **Jira credential** (`AppConfig.jiraCredential`) is intentionally UI-only. It is a `op://` 1Password reference managed outside Crow, and the app resolves it at call time rather than storing a secret — so there is nothing for a CLI verb to write that editing the reference in Settings (or 1Password) does not already cover.

---

## Hooks (Internal)

### `crow hook-event`

Forwards an agent hook event (e.g. `Stop`, `Notification`, `PreToolUse`) to `crowd`. The JSON payload is read from stdin and wrapped in an RPC call. This is wired up automatically by each agent's per-worktree hook config (Claude Code, Cursor, Codex, Grok, Muse, …), with the Crow session UUID baked into the command — you do not invoke it by hand.

```bash
echo '{"tool":"Bash"}' | crow hook-event --session <uuid> --event PreToolUse
```

On success it is silent; on error it prints JSON to stdout.

---

## Exit Codes

- `0` — success
- non-zero — connection error, validation failure, or RPC error (details on stderr)

## Error Responses

When `crowd` returns an RPC error, the command prints JSON of the form:

```json
{"error": "..."}
```

and exits non-zero. Common causes: `crowd` is not running (socket connection refused), an invalid UUID, or a session/terminal that does not exist.
