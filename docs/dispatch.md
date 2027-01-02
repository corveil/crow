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
   agent>`, cut as the heartbeat cuts them (at most 64 workspaces and 16 agent
   kinds, sorted), since Corveil checks a claim against the last heartbeat.
   Corveil lists only your own runs, the oldest first. A listing asks for 25;
   while one comes back full (older runs waiting for approval in the Inbox,
   say, or left for another machine) the next asks for twice as many, up to
   the 500 Corveil lists at once, so a newer run this machine can take is
   still found. A run this machine passes over for good (pinned to another
   machine, or tried before) isn't read again. Errors back off from 15 s to
   5 minutes: a listing, read, claim or completion that gets no answer, or a
   claim answered 429, 502, 503 or 504, ends that destination's poll there,
   and it's tried less often as it backs off. Each destination is polled by
   its own task, and one isn't polled again while its last poll runs: a
   gateway with a long queue, slow answers or none at all delays its own
   runs only, never another gateway's. A run waiting on the hourly budget or
   the concurrency cap isn't read again until that gateway's count is below
   its limit.
   `feature_disabled` (a Corveil feature is off for that org) is checked
   once an hour. An `op://` Corveil key is read once and kept until the
   gateway it serves answers 401 to it; then only that reference is read
   again, never another gateway's, the old key is used until the read
   replaces it (so that gateway keeps its backoff), and a read that fails
   keeps the key read before. So one gateway's revoked key or a locked
   1Password stops no other gateway's polling. Each reference is read in its
   own background task and no pass waits for the reads: an `op read` that
   takes its full timeout delays neither another reference's read nor any
   gateway's runs. A
   destination whose `op://` reference didn't resolve (1Password locked, say)
   is read again every 5 minutes, as the heartbeat does; `crow machine
   dispatch show` says so in `unresolved_keys` and `not_polling` meanwhile,
   and runs that were in flight for that destination before a restart are
   picked up once it resolves.
3. **Checked.** crowd reads the run and checks it, whatever Corveil already
   checked (below).
4. **Claimed and started.** A run that passes is claimed as `crow:<machine
   id>` and started through its RPC's guarded mode. One that came from
   anywhere but your own `crow dispatch` waits in the Inbox first. The
   decision that leads to a claim reads the config and the opt-in again, as
   they are at that moment, not as they were when the poll began: a poll waits
   on Corveil (whoami, the listing, a read per run), and a workspace moved to
   another gateway, or dispatch turned off, during those waits starts nothing,
   and the poll reads none of the rest of its runs.
   A claim Corveil refuses is logged once and tried again by the poll after 5
   minutes, then after twice as long each time, up to an hour, so a refusal
   that repeats doesn't fill the org's audit log.
5. **Completed.** Once the session exists, crowd writes its id into the run
   ledger and onto the session, then completes the run with `{session_id,
   machine_uid, session_name}`, plus `autonomy_error` when the run's merge
   setting isn't in force and `start_warning` when the session's agent didn't
   start or a Manager opened without its prompt. A session that hasn't
   appeared 15 minutes after the claim fails the run. With deterministic
   dispatch on, a `start-work` that failed and was handed to no Manager (the
   issue already has a worktree here, say) fails the run as soon as crowd
   sees it, since nothing will set the issue up; one a Manager took over is
   waited for, since the Manager may still do it. Everything the
   completion carries is fixed text or the run's own values: an RPC's error
   or warning can name local paths, or another workspace's folder, so it
   stays in the ledger and crowd.log, and the sender is told where to look. A completion Corveil doesn't answer (a timeout, a
   429 or a 5xx) is sent again, six times over about two minutes while the
   run's lease is renewed, then by the poll every 5 minutes; the ledger
   records the run `completed` only once Corveil accepts it. If an answer was
   lost and the next try meets a final no, crowd reads the run: Corveil
   showing it completed with this session counts as accepted.

## Turning it on

On the machine that should take sessions:

```bash
crow flag on machines.identity     # Corveil lets only a registered machine claim a run
crow flag on machines.dispatch
crow machine dispatch enable --workspaces Acme,Corveil --kinds work,review \
  --max-concurrent 2 --per-hour 6
crow machine dispatch show
crow machine doctor                # what would still refuse a run here, and the fix for each
```

The [doctor](cli-reference.md#crow-machine-doctor) finds a missing clone, a
repo no workspace tracks, a key Corveil refuses or the SDK runtime being off
before a run does.

Two Corveil switches, per org, are involved: `crow_machines` (the machine
registry, which the heartbeat and the machine list need) and `crow_dispatch`
(sending). An error names the one that is off. A machine can't see whether
`crow_dispatch` is on, so only sending tells.

The opt-in is kept in `machine.json` beside the machine id, not in
`config.json`, so copying a config to another machine doesn't open that
machine to dispatched work. `enable` and `disable` are local-only: a remote
browser can't turn them on. `disable` keeps the lists for the next `enable`.

Each Corveil gateway (one org's base URL and key) counts against
`--max-concurrent` and `--per-hour` on its own: one org's runs never hold
back or refuse another org's, and a refusal's count is that gateway's only.
With two gateways, the machine can start up to twice each limit.

| Flag | What it allows |
|---|---|
| `--workspaces a,b` | The workspaces a run may name. Each must exist here. |
| `--kinds work,explore,review,manager` | The modes a run may ask for. |
| `--agents a,b` | The agents a manager run may name. Default: any installed here. |
| `--max-concurrent N` | Dispatched sessions starting at once, per Corveil gateway (1–10, default 2). A run over it waits for a later poll. |
| `--per-hour N` | Dispatched sessions started in any hour, per Corveil gateway (1–60, default 6). |
| `--require-approval` | Ask in the Inbox before every run, even your own. |

While the flag is on, the heartbeat also carries `capabilities.dispatch:
{enabled, workspaces, kinds}` for the workspaces that destination serves.

## The key it uses

Corveil refuses a gateway key on the dispatch calls. So dispatch needs one of:

- **A machine key** (recommended, [ADR 0057](adr/0057-machine-key-for-dispatch.md)). It may
  only list, claim, complete and send its owner's own Crow sessions. crowd
  sends it on the dispatch calls alone: to list, read, claim, heartbeat and
  complete a run, to send one, to list your machines, and to ask whose key it
  is. Registering this machine, its heartbeat, the live-session push and log
  uploads keep using the gateway key, and so do your agents. No agent ever
  gets the machine key.
- **A full-access key as the workspace's gateway key.** This is what dispatch
  uses when no machine key is set. Every agent in the workspace has that key
  in its environment, and it can read and change your whole org.

**Before you start:** every server of your Corveil must support machine keys.
An older one refuses them, and so can one that is only partly updated. Create
no machine key before then.

**Create.** In Corveil, as yourself: `POST /api/keys` with `"kind":
"machine"`, or the `corveil` CLI. Nobody can create one for you, and Crow's
Connect can't create one yet. Make one for each machine, so that losing a
machine means revoking one key. Then, on that machine:

```bash
crow gateway machine-key set --workspace Acme                  # asks for the key, without showing it
crow gateway machine-key set --workspace Acme --workspace Beta \
  --op-reference "op://Private/Crow machine key/credential"    # or keep it in 1Password
crow machine doctor --workspace Acme                           # does Corveil accept it, and is it the right org's?
crow machine dispatch show                                     # "credential": "machine_key"
```

**Confirm the org,** for a gateway that Connect didn't make. A run queued in one
org must never start in another org's workspace, and Corveil won't tell Crow
which org a plain gateway key belongs to. Until you say, dispatch takes and
sends nothing there. The doctor names the machine key's org and prints the
command. Run it only if the workspace's own gateway key is from that org too:

```bash
crow gateway machine-key confirm-org --workspace Acme --org 3f2b8c1e-0000-4000-8000-00000000000a
```

From then on, a machine key from any other org is refused. Changing the
gateway's key or address means confirming again. Crow can't see a change inside
1Password: if you put another org's gateway key behind the same `op://`
reference, confirm again yourself. A gateway from Connect needs none of this,
because Connect knows its org.

Set the key on every workspace that dispatches: one without a machine key still
uses its gateway key. One key serves all workspaces of the same org. When all
of them have one, replace the full-access gateway key with a plain gateway key
and revoke the full-access one.

The key is stored in `config.json` beside the gateway key, and no command, page
or log shows it again. An agent runs as your own user, so it could still read
that file: an `op://` reference keeps the key out of it.

**Replace.** Create a second key, run `crow gateway machine-key set` again
(or change the 1Password item), check `crow machine dispatch show`, then revoke
the first. A key behind an `op://` reference is read again once Corveil refuses
the old one.

Let runs in progress finish first (`crow machine dispatch show` lists them).
Crow files a run under the key it was claimed with, so a completion still
waiting to be sent when you set, change or clear the key never goes out:
Corveil fails that run when its lease lapses, though the session itself goes
on. The same holds for changing a gateway key that dispatch uses.

**Revoke.** Disable or delete the key in Corveil. Its next call is refused.
**This doesn't stop a run it has already claimed:** Corveil gave that run a
token of its own, and the session it started goes on. Cancel the run in
Corveil and stop the session in Crow. `crow gateway machine-key clear` only
removes the key from this machine, and dispatch then uses the gateway key
again.

**When it doesn't work,** dispatch for that workspace stops, and `crow machine
dispatch show` and crowd.log say why: Corveil refused the key, 1Password
couldn't be read, the stored value isn't a machine key, the key belongs to
another org than the workspace's gateway, or nobody has confirmed that
gateway's org. crowd never uses the gateway key in its place.

A gateway edit keeps the machine key while the base URL stays the same. A new
base URL removes it, because it belongs to the old Corveil, and the answer says
so.

## The checks

Before claiming, crowd checks every run against this machine's own settings,
read as they are at that moment:

| Check | A run fails it when |
|---|---|
| `requester` | `requested_by` isn't the user the workspace's dispatch key belongs to (`/api/auth/whoami`). While that user isn't known (the gateway's `whoami` hasn't answered since the key was read or rejected, or since dispatch was turned back on), no run is checked at all: each stays queued, neither claimed nor failed, until a poll has the answer, since Corveil gives a run one attempt. An Approve then says so and leaves the card up. |
| `workspace` | The workspace isn't allowlisted, isn't configured here, or isn't served by the Corveil gateway the run was queued on. Each gateway is one org's, so a run queued in one org never starts a session in a workspace on another org's gateway, even when it is pinned to this machine. Two workspaces of one org can each carry their own key on the same Corveil: Corveil lists a run under every key of the org, so a key that doesn't serve the run's workspace leaves it for the key that does (same base URL, same `org_id` by `whoami`) and doesn't fail it. While the other key's org isn't known (its `whoami` hasn't answered, its `op://` key hasn't been read yet, or Corveil sends no `org_id`) the run stays queued; it is never started through a key that doesn't serve its workspace. |
| `mode` | The mode is unknown or not allowlisted. |
| `agent` | It names an agent that isn't installed or allowlisted, names one for a review run (`start-review` picks the review's agent itself, and with cross-model review it can take the other model family from the pull request's work session), or names one other than this machine's for a work run (a ticketless one starts Claude Code). Only a manager run chooses its agent. |
| `autonomy` | It carries an `autonomy` this machine doesn't know (`ship`, `ask` and `hold`, or the older `full-send` for Ship and `full-stop` for Hold), or carries one for a review or manager run. A merge setting is never dropped: the sender would get a session without it. |
| `request` | The request doesn't fit the mode: work needs a `ticket_url`, or a `prompt` with a `repo` (`owner/repo`) for ticketless work; explore a `ticket_url`; review a `pr_url`; manager a `prompt`. |
| `ticketless` | A ticketless work run, on a machine with the SDK runtime off for work sessions: `spawn-child` needs it. |
| `repo` | A ticketless work run's repo isn't tracked by the run's workspace, or that workspace's folder holds no clone of it. |
| `url` | The URL doesn't parse, its repository isn't tracked by the run's own workspace, or the session would open in another workspace. `work-on-issue` and `start-review` find the workspace again from the repo (a workspace naming the repo exactly beats one matching it by a glob, then the earlier in the config wins; for a Jira issue, the first workspace tracking its project). If that isn't the run's workspace, the session would run on that workspace's gateway, perhaps another org's, so the run is refused. The URL is rebuilt from its validated parts, as for MCP spawns ([ADR 0019](adr/0019-read-only-mcp-server.md)). |
| `workspace` (placement) | A work or explore run whose issue `start-work` wouldn't set up in the run's workspace. `start-work` puts an issue in the workspace that claims its repo only when that workspace's folder holds a clone of it (in the folder, or through its worktrees); otherwise in the one workspace whose folder does, whichever org's gateway it is on. crowd works out the placement the same way (`StartWorkPlacement.resolve` over the workspace folders) before claiming, and refuses unless it is the run's workspace. That check reads only the folders, so a run for a repo with no clone here, or one whose clone has the repo's old name, is refused, though `start-work` itself would [clone or find it](cli-reference.md#crow-start-work). The reason doesn't name the other workspace. |
| `prompt` | The prompt is too large or carries control characters. |
| `hourly-budget` | This machine already started, or is starting, `--per-hour` sessions dispatched through the gateway the run was queued on in the last hour. A run claimed and still starting counts, so one poll can't start more than the budget allows. Other gateways' runs don't count. |

A run **pinned** to this machine that fails a check is claimed and completed
with a non-retryable error naming the check, so the person who sent it sees
why. A run **routed by workspace** that fails one is left in the queue for
another of your machines, and each reason is logged once. This machine looks
at it again as soon as its config, its opt-in or its installed agents change
(you fixed the cause, say with `crow machine dispatch enable`), and every 5
minutes otherwise, for a cause they don't cover (a clone made since). Over the
hourly budget or the concurrency cap, a routed run waits and is looked at
again once that gateway's count is below its limit. Over the
concurrency cap (`--max-concurrent` sessions from its gateway still
starting), a pinned run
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
flags are on at that moment, even while the card is still up. It checks the run
again against the config as it is then, not as the last poll saw it. The
gateway the run was queued on must still serve its workspace. If the workspace
moved to another gateway while the card was up, Approve starts nothing and takes
the card down. The next poll then decides again: another key of the same org
that serves the workspace now puts the card back up, and a workspace now on
another org's gateway is refused.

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
| `work`, `explore` | `work-on-issue` with the rebuilt issue URL (`explore: true` for explore) and the run's `workspace` |
| `work` with a prompt and a repo | `spawn-child` with no parent (crow#1823): a top-level ticketless session in the run's `workspace`, on a new `feature/<slug>` branch of the repo, with the prompt behind the marker as its task |
| `review` | `start-review` with the rebuilt pull request URL |
| `manager` | `create-manager --prompt` with the prompt behind the marker, in the run's workspace, with its agent |

`work-on-issue` runs `start-work` with the run's workspace: `start-work` sets
the issue up there or not at all (step `workspace_pin`, which opens no
fallback Manager).

`work-on-issue` returns before the session exists. So crowd waits up to 15
minutes for it and takes the
newest work session created since the start whose ticket URL is the run's,
whose worktree is in the run's workspace folder, and that no other run
claimed. A session that opened in another workspace is never taken, so its id
never goes back to the run's org; the run fails at the timeout instead. If you
open the same issue yourself in that workspace in those minutes, your session
can be the one marked with the run.

`autonomy` ([the merge setting](automation.md#the-merge-setting)) is passed
through: once a work session exists, crowd sets it with `set-autonomy` and
reads back what is in force. Ship and Hold travel as `full-send` and
`full-stop`, the words a machine on an older Crow knows; Ask me travels as
`ask`, which such a machine refuses.
If the call fails, or its answer shows another setting in force, or for Ask
me and Hold a `warning` that `crow:merge` or GitHub auto-merge couldn't be
taken off the session's pull request, the run still completes with the session (it exists), and
the completion's output carries `autonomy_error`; `crow dispatch` prints it
as a `warning`. The sender gets a fixed sentence; the full reason is the
run's `autonomy_detail` in `crow machine dispatch show`. The merge setting is
kept in the ledger, so a crowd that restarts before the session appears
sets it on the session it finds, or sends `autonomy_error`. The dispatch
opt-in's own hourly budget stands in for the MCP spawn rate limit.

A start RPC that fails fails the run with "the session didn't start: <RPC>
failed on that machine"; its own error stays in the ledger and crowd.log.

`spawn-child` and `create-manager` can return a session whose agent isn't
working on the run: `agent_started: false` (no SDK runtime, or the agent
failed to start) or `seeded: false` (the Manager opened without its prompt).
The run still completes with the session, and the completion's output
carries `start_warning`, so the sender doesn't take an idle session for work
in progress; `crow dispatch` prints it as a `warning`. The sender gets a
fixed sentence; the RPC's own warning, which names local paths and the
command that starts the agent, stays in the ledger (`start_warning` in `crow
machine dispatch show`) and in crowd.log.

## Records

- **The ledger**, `dispatch-runs.json` in Application Support (mode 0600,
  written through a temp file created 0600, so never readable by others):
  every run this machine claimed, its state (`starting`, `started`,
  `completed`, `failed`, `refused`, `declined`), its session and its error.
  It is written when the claim succeeds and again with the session before the
  run is completed, so a run Corveil delivers again starts nothing, and a run
  crowd was starting when it stopped is finished after a restart, never
  started twice. While a run is in flight its entry also holds the claim's
  run token: Corveil can require it (not the API key) on the lease's
  heartbeat and on the completion, so a restarted crowd and the poll's
  re-send of a completion use it. The token is dropped when the run finishes,
  and is never logged or shown by `crow machine dispatch show`. An unfinished run whose Corveil destination isn't available
  (it left the config, or its `op://` key doesn't resolve, so there's no key
  to complete it with) is closed as failed here once its lease has lapsed,
  20 minutes after the claim; Corveil fails it on its own. Nothing is closed
  this way while an `op://` key hasn't had its first read, as just after a
  restart: the run may be that key's, and is picked up once it's read. A completion
  Corveil never accepts is sent for a day, then closed as failed here.
  A ledger that can't be read is logged and kept as
  `dispatch-runs.json.corrupt`; crowd starts a new one, so that hour's budget
  starts over and runs in flight aren't resumed (Corveil fails them when
  their leases lapse). It keeps the last 500 finished runs, and past them
  every run that started in the last hour, which the hourly budgets count: no
  number of refusals, on any gateway, pushes a recent start out.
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
crow dispatch --host "Mac mini" --workspace Acme --repo acme/widgets \
  --prompt "Make the flaky upload test deterministic" --autonomy hold   # ticketless work
crow dispatch-status 0b5c6a52-5f0e-4a43-9a51-6f1f0c2d9e10
```

`crow dispatch` queues the run with the workspace's own [key](#the-key-it-uses)
(its machine key, else its gateway's), and no other: the workspace must be configured on the sending
machine, and if its gateway can't be used there (no session-log upload, or
an `op://` key that didn't resolve), the send is refused with the reason and
nothing goes to Corveil. Only that workspace's key is read: another
gateway's `op://` reference, slow or locked, never holds a send up. It then
prints the run id, then waits (up to 15 minutes, `--wait-seconds`) and prints
the session the machine started, asking only the gateway the run was queued
on; `--no-wait` returns at once.
`--host` takes a machine id, a label from `crow machines list`, or `auto`.
An id or a label is looked up among the machines registered on the
workspace's gateway, in any case, and the run is addressed to the id as
Corveil registered it.
`--mode` defaults from the URL; a `--prompt` with `--repo` is ticketless work,
and a `--prompt` alone a Manager. `--autonomy` (`ship`, `ask` or `hold`)
is for work and explore runs only. `crow dispatch` is local-only.
`crow dispatch-status` asks every Corveil destination at once, each reading
its own key, and the first that knows the run answers: a gateway that
doesn't answer, or whose `op://` key can't be read, neither ends the search
nor holds it up. `crow machines list` also asks every gateway at once.

## Picking the machine

With the `machines.picker` [trial flag](trial-flags.md) on (crow#1832, off by
default), you can say which machine a new Manager runs on, or let Crow pick
the least-loaded one. With **No repo** picked, [New](automation.md#new-one-box-that-starts-anything)
gets a **Host** select (This machine, each of your other machines, and
Automatic; `⌘⇧H` cycles it), and
`crow create-manager` takes `--host this|<machine>|auto`. This machine starts
the Manager as before. Another machine gets it through dispatch, pinned to
it, with your first message as its brief, so it must take dispatch for the
workspace, and a first message (of up to 16 KB) is required. With the trial
on, `crow dispatch --host auto` uses the same scorer instead of leaving the
run to whichever machine polls first, unless no machine it can confirm takes
the run (below).

```bash
crow machines list --workspace Acme --mode manager   # each machine's load, weight, score or skip reason, and Automatic's pick
crow create-manager --workspace Acme --host auto --prompt "Triage the inbox"
crow create-manager --workspace Acme --host "Mac mini" --prompt-file brief.md
crow machines weight "Mac mini" prefer               # prefer, normal, less or manual
crow machine set --always-on false                   # this machine sleeps at night
crow machines picks --days 7                         # each machine's share of the picks
crow spawn-child --host "Mac mini" --workspace Acme --repo widgets --task "Fix the login font"
```

**What it reads.** While the flag is on, each heartbeat carries this
machine's `resources`: its cores, the CPU averaged over the last minute,
total and available memory, and when they were sampled (`host_statistics`
and `sysctl` on macOS, `/proc` on Linux). On macOS, available memory is the
empty pages plus the file-backed ones, each page counted once. The heartbeat also says whether the
machine stays up: by default one with no battery does, and `crow machine set
--always-on` overrides that. With the flag off, the heartbeat carries no
`resources`.

**How it scores.** The candidates are this machine, scored from a sample
taken there and then, and each machine the workspace's gateway lists that is
online, advertises the workspace (and the agent, when one is named), and
hasn't turned dispatch off. Before `crow dispatch --host auto` pins a run to
this machine, it asks this machine's own dispatch policy, the checks the run
meets when it arrives, about the run as it would be sent: the agent, the
issue's repo tracked and cloned so it opens in the workspace, a ticketless
run's SDK runtime and clone, and the hourly budget. A run it
would refuse isn't pinned here (`refused_here`, with the policy's words in
`refusal`), since a pinned run that fails a check is claimed and failed.
`crow machines list` is told only the agent, so it checks that alone.
Another machine's policy runs where the run lands. A machine is passed over when its sample is more
than 90 s old or more than 5 s in the future, its CPU is 95% or more, 5% or
less of its memory is free, or its weight is Manual only. A sample's age
counts from the earlier of its own stamp and Corveil's receipt of its
heartbeat, so a machine whose clock runs ahead isn't passed over for it.

**A machine whose opt-in isn't known.** Corveil keeps a heartbeat's
workspaces and agents, but not its dispatch block, so whether another
machine takes dispatch is unknown here. A machine that hasn't opted in never
polls: a run pinned to it would wait, unclaimed, until it expires. So
Automatic never picks such a machine (`dispatch not confirmed` in the select,
`dispatch_unconfirmed` in `crow machines list`); you can still pick it by
hand, and the reply's warning then names the run that `crow dispatch-status`
follows. New says when Automatic kept a Manager here
because of it. `crow dispatch --host auto` never pins a run to such a
machine; when one would rank first, it doesn't pin the run to the next best
either, which would take that machine away from `auto`. The run goes to
Corveil's routing, as with the trial off (the first opted-in machine to poll
takes it, this one included), and the reply names the machine passed over.
A machine whose opt-in isn't known and that sends no fresh load sample
(`machines.picker` off there, or an older Crow) can't be scored, so it might
rank first too: `crow dispatch --host auto` leaves the run to Corveil's
routing for it as well, unless the best machine that can take the run stays
up and it doesn't. Its reason is the sample's (`no load sample`), and
`dispatch_confirmed: false` on its row in `crow machines list` says the
opt-in is unknown. Once Corveil returns a machine's dispatch block, it is
checked like this machine's. The rest score
weight × cores × (1 − CPU) × free memory. A machine that stays up beats one
that doesn't, whatever the score; among equals the higher score wins, and a
tie goes to this machine. The weights are Prefer (100), Normal (50, the
default), Less often (25) and Manual only (0). Each crowd keeps its own, in
`machine.json`, and sets them in Settings → Integrations → Machines or with
`crow machines weight`. A run left to Corveil's routing isn't scored, so no
weight applies to it: the first opted-in machine to poll takes it, even one
set to Manual only or busy.

**Picking by hand.** In the dialog, another machine that can't take the
session is greyed out with the reason: offline, over 95% CPU, low memory,
workspace missing, or dispatch off. One set to Manual only, without a fresh
sample, or whose opt-in isn't known can still be picked by hand; Automatic
won't pick it. Another machine also needs a first message of up to 16 KB,
which Create asks for. The dialog asks for the machines again when the first
message goes from blank to typed (or past 16 KB) and back, so its note, the
greyed machines and Automatic say what Create will do with the message as
typed. A host you picked stays picked: if that answer greys it out or leaves
it out (the gateway didn't answer), Create waits and says why until you pick
another, and each Create asks for the machines again, so it goes ahead once
that host can take it. If Create fails, the dialog stays open with the
reason and the message kept. If the browser stops waiting first (Automatic or another
machine allows 90 s, for the gateway's key and machines), or its connection
to Crow closes, it says the Manager may still start, so check the sidebar
here and on your other machines before creating another. If Corveil doesn't
answer the send itself, or a proxy in front of it answers 502 or 504, the
run may be queued all the same, and the dialog says so, naming the
machine. This machine is
never greyed out: it starts the session itself, so its load is shown beside
it but not held against you. Automatic still passes it over for an agent
that isn't installed here. When the workspace's gateway can't be asked (a
locked key, a timeout), the note says the other machines couldn't be listed
and why, and the toast and the pick log say Automatic chose among this
machine alone. `crow create-manager --host` refuses a machine
the dialog greys out, with the same reason. When Automatic finds no machine, the error names each
one and why it was skipped, and nothing is started. A remote browser can
start a Manager only on this machine: sending one elsewhere spends the
workspace gateway's Corveil key, so it is local-only, like `crow dispatch`.

**A session with no ticket** (crow#1941). New gets the same Host select for
text with a repo, and `crow spawn-child` takes `--host` for a session with no
parent. This machine starts the session as before. Another machine gets a ticketless `work` run,
pinned to it, with the workspace, the repo as `owner/repo` (read from the
`origin` of its clone here) and the prompt, which it starts with its own
`spawn-child` (above). There is no session to wait for here, so its
row goes once crowd answers, and a toast names the machine and the run for
`crow dispatch-status`. That machine refuses the run unless the
SDK runtime for work sessions is on there,
the repo is tracked by its workspace, and that workspace's folder holds a
clone of it (the `ticketless` and `repo` refusals above), none of which it
advertises, so a
pick by hand warns of it, and Automatic keeps a ticketless session on this
machine (`ticketless sessions not confirmed` on the others,
`ticketless_unconfirmed` in `machines-list`), without asking the gateway.
When Corveil doesn't answer the send, New treats it as a lost answer:
the prompt leaves the box, so Enter can't queue it twice, and its row says
it may be queued there until you dismiss it. Another machine starts it with its
own agent, model, effort and mode, so New greys those out. A link, and an
epic's cascade, always start on this machine.

**The pick log.** Every pick, by hand or automatic, through New,
`crow create-manager --host`, `crow spawn-child --host` or
`crow dispatch`, goes to
`{devRoot}/.claude/machine-picks.jsonl`: when, the workspace and kind, the
machine chosen, each candidate's weight, CPU, free memory, score or skip
reason, and whether the session started, was queued or failed. `crow machines
picks --days N` sums it: each machine's share of the picks that landed, how
many no machine could take or failed, and how many dispatch runs were left
to Corveil's routing. A Manager started without a host
(`crow create-manager` without `--host`) isn't a pick.

`machines.picker` is a one-week trial owned by `dhilgaertner`. It is
measured by the always-on Mac mini's share of the sessions the picker
placed, from the pick log (`crow machines picks --days 7` on the MacBook;
before the trial, every Manager started on the MacBook). Automatic never
picks a machine that is offline, over 95% CPU or low on memory, so no
automatic pick can land on one. Until Corveil returns the Mac mini's dispatch opt-in,
Automatic keeps Managers on the MacBook, so the Mac mini's share comes from
picks made by hand.

## The trial

`machines.dispatch` is a one-week trial owned by `dhilgaertner`, measured by
the sessions started by dispatch per week, and how many dispatch runs were
refused, declined or failed (`crow machine dispatch show` lists the recent
ones).
