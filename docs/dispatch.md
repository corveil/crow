# Dispatch: send a session to another of your machines

Crow can start a session on another machine you own (crow#1824). You queue it
in Corveil from one machine (`crow dispatch`), or a Corveil decision queues it
for you, and the machine it is meant for takes it from Corveil's queue, checks
it against its own allowlist, and starts it through the same guarded paths an
MCP client uses.

Everything here is behind the `machines.dispatch` [trial flag](trial-flags.md)
and an opt-in on each machine. Both are off by default.

## How a run travels

1. **Queued.** `crow dispatch` (or a Corveil decision) asks Corveil to queue a
   `crow-session` worker run. Corveil (T11 of epic #1808) stamps who asked
   (`requested_by`) from the credential and where it came from (`source`:
   `interactive` for anything sent as you, whether by `crow dispatch` or by
   an MCP client signed in to Corveil as you). A run either names one
   machine (`host:<machine id>`) or any of your machines that has the
   workspace (`ws:<workspace>`, `--host auto`).
2. **Listed.** Every 15 s, each opted-in machine asks every Corveil
   destination it heartbeats to (an uploading workspace's gateway, see
   [machine identity](session-log-collector.md#machine-identity-and-heartbeat-crow1821))
   for claimable runs matching its caps: `crow`, `host:<its id>`, `ws:<each
   opted-in workspace that destination serves>` and `agent:<each installed
   agent>`. Corveil lists only your own runs. Errors back off from 15 s to
   5 minutes; `feature_disabled` (Corveil's dispatch is off for that org) is
   checked once an hour.
3. **Checked.** crowd reads the run and checks it, whatever Corveil already
   checked (below).
4. **Claimed and started.** A run that passes is claimed as `crow:<machine
   id>` and started through its RPC's guarded mode. One that came from
   anywhere but your own `crow dispatch` waits in the Inbox first.
5. **Completed.** Once the session exists, crowd writes its id into the run
   ledger and onto the session, then completes the run with `{session_id,
   machine_uid, session_name}`. A session that hasn't appeared 15 minutes
   after the claim fails the run.

## Turning it on

On the machine that should take sessions:

```bash
crow flag on machines.identity     # Corveil lets only a registered machine claim a run
crow flag on machines.dispatch
crow machine dispatch enable --workspaces Acme,Corveil --kinds work,review \
  --max-concurrent 2 --per-hour 6
crow machine dispatch show
```

The opt-in is kept in `machine.json` beside the machine id, not in
`config.json`, so copying a config to another machine doesn't open that
machine to dispatched work. `enable` and `disable` are local-only: a remote
browser can't turn them on. `disable` keeps the lists for the next `enable`.

| Flag | What it allows |
|---|---|
| `--workspaces a,b` | The workspaces a run may name. Each must exist here. |
| `--kinds work,explore,review,manager` | The modes a run may ask for. |
| `--agents a,b` | The agents a manager run may name. Default: any installed here. |
| `--max-concurrent N` | Dispatched sessions starting at once (1–10, default 2). A run over it waits for a later poll. |
| `--per-hour N` | Dispatched sessions started in any hour (1–60, default 6). |
| `--require-approval` | Ask in the Inbox before every run, even your own. |

While the flag is on, the heartbeat also carries `capabilities.dispatch:
{enabled, workspaces, kinds}` for the workspaces that destination serves.

## The checks

Before claiming, crowd checks every run against this machine's own settings:

| Check | A run fails it when |
|---|---|
| `requester` | `requested_by` isn't the user this machine's Corveil key belongs to (`/api/auth/whoami`). |
| `workspace` | The workspace isn't allowlisted, isn't configured here, or isn't served by the Corveil gateway the run was queued on. Each gateway is one org's, so a run queued in one org never starts a session in a workspace on another org's gateway, even when it is pinned to this machine. |
| `mode` | The mode is unknown or not allowlisted. |
| `agent` | It names an agent that isn't installed or allowlisted, or names one for a work or review run (those start the agent this machine is configured for). |
| `request` | The request doesn't fit the mode: work and explore need a `ticket_url`, review a `pr_url`, manager a `prompt`. |
| `ticketless` | A work run with a prompt and no issue: ticketless sessions (crow#1823) aren't supported yet. |
| `url` | The URL doesn't parse, its repository isn't tracked by the run's own workspace, or the session would open in another workspace. `work-on-issue` and `start-review` take no workspace: the session finds its own from the repo (a workspace naming the repo exactly beats one matching it by a glob, then the earlier in the config wins; for a Jira issue, the first workspace tracking its project). If that isn't the run's workspace, the session would run on that workspace's gateway, perhaps another org's, so the run is refused. The URL is rebuilt from its validated parts, as for MCP spawns ([ADR 0019](adr/0019-read-only-mcp-server.md)). |
| `prompt` | The prompt is too large or carries control characters. |
| `hourly-budget` | This machine already started, or is starting, its `--per-hour` dispatched sessions in the last hour. A run claimed and still starting counts, so one poll can't start more than the budget allows. |

A run **pinned** to this machine that fails a check is claimed and completed
with a non-retryable error naming the check, so the person who sent it sees
why. A run **routed by workspace** that fails one is left in the queue for
another of your machines, and logged once. Over the hourly budget or the
concurrency cap, a routed run waits and is looked at again. Over the
concurrency cap (`--max-concurrent` sessions still starting), a pinned run
waits too, since a start finishes within minutes; over the hourly budget
it is refused, so the sender learns why instead of waiting up to an hour.

## Approval

A run whose `source` isn't `interactive` (a Corveil decision, say), or any run
when `--require-approval` is set, waits for you. It shows in the web Inbox as a
**Dispatch** card, even with the Agent SDK runtime off: who asked, where from,
the workspace, the repo or URL, the mode, the agent, and the prompt behind the
marker the session would get. **Approve** claims it and starts it; budget and
concurrency don't hold back a run you approved, but it counts toward both.
**Decline** claims it and fails it with "declined by the operator". From a
terminal: `crow machine dispatch approve <run id>` and `decline <run id>`.
Approve fails closed: it starts nothing unless dispatch is enabled and both
flags are on at that moment, even while the card is still up.

Your own `interactive` runs start without asking, and Corveil marks as
`interactive` everything sent as you, including runs from an MCP client you
signed in to Corveil. With the defaults, such a client can start a Manager
here with its own prompt, held back only by the allowlists and the hourly
budget. To see every run before it starts, enable dispatch with
`--require-approval`.

## How it starts

Each mode goes through its existing RPC in its guarded MCP mode, with the run
as the caller (`[via Corveil dispatch: <run id>] `), so it gets the ADR 0019
audit line, URL rules, the primary Manager's opt-out and its agent-pane check:

| Mode | RPC |
|---|---|
| `work`, `explore` | `work-on-issue` with the rebuilt issue URL (`explore: true` for explore) |
| `review` | `start-review` with the rebuilt pull request URL |
| `manager` | `create-manager --prompt` with the prompt behind the marker, in the run's workspace, with its agent |

`work-on-issue` returns before the session exists: it asks the primary
Manager to set it up. So crowd waits up to 15 minutes for it and takes the
newest work session created since the start whose ticket URL is the run's,
whose worktree is in the run's workspace folder, and that no other run
claimed. A session that opened in another workspace is never taken, so its id
never goes back to the run's org; the run fails at the timeout instead. If you
open the same issue yourself in that workspace in those minutes, your session
can be the one marked with the run.

`autonomy` (crow#1817) is passed through: once a work session exists, crowd
sets its merge mode with `set-autonomy`. The dispatch opt-in's own hourly
budget stands in for the MCP spawn rate limit.

## Records

- **The ledger**, `dispatch-runs.json` in Application Support (mode 0600,
  written through a temp file created 0600, so never readable by others):
  every run this machine claimed, its state (`starting`, `started`,
  `completed`, `failed`, `refused`, `declined`), its session and its error.
  It is written when the claim succeeds and again with the session before the
  run is completed, so a run Corveil delivers again starts nothing, and a run
  crowd was starting when it stopped is finished after a restart, never
  started twice. An unfinished run whose Corveil destination has left the config
  (so there's no key to complete it with) is closed as failed here once its
  lease has lapsed, 20 minutes after the claim; Corveil fails it on its own.
  A ledger that can't be read is logged and kept as
  `dispatch-runs.json.corrupt`; crowd starts a new one, so that hour's budget
  starts over and runs in flight aren't resumed (Corveil fails them when
  their leases lapse).
- **The session** carries `dispatch_run_id` and `dispatch_requested_by`
  (`get-session`, `list-sessions`), and its header in the web UI says it was
  sent through Corveil dispatch.
- **crowd.log** gets one `[dispatch]` line per claim, approval, refusal and
  start. No line holds a key.

## Sending one

```bash
crow machines list                                   # your machines, online, and whether each takes dispatch
crow dispatch --host "Mac mini" --workspace Acme --url https://github.com/acme/widgets/issues/42
crow dispatch --host auto --workspace Acme --url https://github.com/acme/widgets/pull/7     # review
crow dispatch --host 6F1C2A3B-0D4E-4F50-8A61-7B82C93D0E1F --workspace Acme \
  --prompt "Find out why the nightly build is slow" --agent codex
crow dispatch-status 0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10
```

`crow dispatch` queues the run with the Corveil key of the workspace's
gateway, prints the run id, then waits (up to 15 minutes, `--wait-seconds`)
and prints the session the machine started; `--no-wait` returns at once.
`--host` takes a machine id, a label from `crow machines list`, or `auto`.
`--mode` defaults from the URL. `crow dispatch` is local-only.

## The trial

`machines.dispatch` is a one-week trial owned by `dhilgaertner`, measured by
the sessions started by dispatch per week, and how many dispatch runs were
refused, declined or failed (`crow machine dispatch show` lists the recent
ones).
