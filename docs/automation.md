# Automation

Crow automates the boring parts of moving a ticket from "assigned" to "merged". This page is the single source of truth for what each automation does, how to turn it on or off, and where the toggles live.

## Lifecycle

A fully automated ticket walks through these stages:

1. **Assignment** — an issue is assigned to you. If it carries the `crow:auto` label *and* the **Auto-launch workspaces** toggle is on (off by default — #312), Crow auto-creates a workspace for it (#211). A `crow:explore` label on the same watcher bootstraps an exploration session instead (CROW-1149); if both labels are present, `crow:auto` wins.
2. **Workspace** — a git worktree is created, ticket metadata is captured, and the issue is moved to "In Progress" on the project board. For **GitHub** this is a Projects v2 status mutation; for **Jira** it transitions the work item to the status `jiraStatusMap` maps `In Progress` → (see [Jira status transitions](#jira-status-transitions)).
3. **Session** — Claude Code launches in plan mode with the issue context. Worker sessions inherit the configured permission mode; the Manager terminal can launch with `--permission-mode auto` (#189).
4. **PR open** — when Claude pushes the branch and you open a PR, Crow auto-suggests opening one if you forget (#213).
5. **Review** — repos that opt in get a review session auto-started when the PR turns reviewable (#209). The review board lets you batch-start, bulk-delete, and filter sessions (#207, #210, #212, #220, #226, #231).
6. **Status response** — Crow can prompt Claude to fix changes-requested reviews and failing CI runs without you typing anything (#214).
7. **Completion** — the session moves to Completed when its ticket closes or, if it has no ticket, when its PR merges or closes (#1815). Both need positive evidence, not mere absence from the open-issue list (#182): a ticketed session with a PR link completes once that PR is MERGED/CLOSED and the ticket is no longer open, and one without a PR once its ticket is in the recently-closed set. The ticket may be `set-ticket` **or** an `add-link --type ticket` row (CROW-1244). A session with neither a ticket nor a PR stays open. Session analytics are emitted via Claude Code's OpenTelemetry pipeline (#137).

## Settings → Automation tab

PR #228 split every automation toggle out of General into its own tab. Open **Settings → Automation** to find:

> **Also drivable from the CLI (#812).** `crow automation get` prints the whole tab as one JSON payload; `crow automation set` patches the toggles. Both surfaces write the same `config.json` through the same lock, and the daemon's mtime poll broadcasts `configReloaded`, so an open Settings modal and a CLI write stay in agreement. See [CLI Reference → Automation Commands](cli-reference.md#automation-commands). The config key named in each toggle entry below is its flag name in kebab-case (`autoMergeWatcherEnabled` → `--auto-merge-watcher-enabled`).
>
> The tab's three **list** fields under Reviews and Tickets are `AppConfig.defaults` fields, so `crow defaults set` writes them (`--add-exclude-review-repo`, …) — `crow automation get` echoes them read-only. The **Manager AI gateway** editor has its own local-only verb (`crow gateway`), and the **Jira (status fetch)** credential stays UI-only.

### Reviews

- **Excluded Repos** — comma-separated list of repos to hide from the review board, sidebar badge counts, and review notifications. Supports `*` wildcards: `zarf-dev/*` hides every repo in the org; `bmlt-enabled/yap` hides one. Backed by `defaults.excludeReviewRepos` in `{devRoot}/.claude/config.json`. Per-workspace auto-review opt-ins (#209) are configured separately in **Workspaces → edit workspace**.

### Tickets

- **Excluded Repos** — comma-separated, wildcard-aware list of repos to hide from the ticket board, pipeline counts, and auto-create candidates. Backed by `defaults.excludeTicketRepos`. An issue in an excluded repo will not be considered for auto-create even if it carries the `crow:auto` label.

### Remote Control

- **Enable remote control for new sessions** — when on, new Claude Code sessions launch with `--rc` so you can drive them from claude.ai or the Claude mobile app. Each session's remote name matches its Crow session name. Backed by `remoteControlEnabled`. Off by default.

### Manager Terminal

- **Launch in auto permission mode** — passes `--permission-mode auto` to the Manager's `claude` invocation so orchestration commands (`crow`, `gh`, `git`) run without per-call approval prompts. Default **on**. Claude Code 2.1.257–2.1.338 could stall auto mode once on the first file Read outside `{devRoot}` (CROW-1176); 2.1.339 removed that prompt (#1673). Crow does not bypass such prompts, and `--permission-prompts none` is print-mode only so it is not wired (CROW-1215). Requires:
  - Claude Code **2.1.83+**
  - **Max / Team / Enterprise / API** plan
  - **Anthropic** API provider (not Bedrock / Vertex / Foundry)
  - A supported model: **Sonnet 4.6**, **Opus 4.6**, or **Opus 4.7**
  - On Team / Enterprise plans, an admin must enable auto mode in Claude Code admin settings.

  Turn this off if your account reports auto mode as unavailable. Worker sessions and CLI-spawned terminals are unaffected. Takes effect on next app launch — the Manager's stored command is rebuilt on hydration.

### Jira MCP

`acli` cannot set a Jira assignee (at create or after) and its transitions are unreliable, so every ticket Crow filed landed unassigned. The **agent-side** Jira flow (create-with-assignee, assign/reassign, transition, fetch, comment) now routes through the **`jira` MCP server** (`sooperset/mcp-atlassian`, Docker stdio) using the `jira_*` tools. Crow's in-app issue-board polling and auto-complete still use `acli` (that path works); only the agent flow moved.

The `jira` server is configured **globally** in `~/.claude.json`'s top-level `mcpServers` (Docker stdio with `JIRA_URL` / `JIRA_USERNAME` / `JIRA_API_TOKEN`), so it is auto-loaded and trusted in **every** Claude Code session — worktrees, the Manager, and cron jobs. Crow therefore injects nothing: there is no per-session `.mcp.json` or `enabledMcpjsonServers` entry to write (CROW-528). The launched agent (and the `/crow-create-ticket`, `/crow-workspace`, `/crow-batch-workspace` skills) call the `jira_*` tools — `jira_get_issue`, `jira_create_issue`, `jira_update_issue`, `jira_transition_issue` (+ `jira_get_transitions`), `jira_add_comment`, `jira_get_user_profile` — instead of `acli`. `gh`/`glab` GitHub/GitLab task paths are untouched.

<a id="atlassian-mcp-headless-auth"></a>
**Headless auth — one-time setup.** The `jira` server authenticates with a **personal API token** via the `JIRA_*` env vars in its `~/.claude.json` entry. Create the token at <https://id.atlassian.com> → Security → API tokens and set `JIRA_URL` (your `https://<site>.atlassian.net`), `JIRA_USERNAME` (account email), and `JIRA_API_TOKEN`. The same global config serves the Manager and cron jobs, so no Crow-side credential is needed for the agent flow.

> **In-app status fetch.** The "Fetch from Jira" button in **Settings → Workspaces** (the #523 status map) calls Jira's REST API *directly from the crowd process*, which cannot use the MCP. That one feature uses a small **Settings → Automation → Jira (status fetch)** credential (`JIRA_USERNAME` + an `op://`/plaintext API token), stored in `config.json` as `jiraCredential`. It is unrelated to the agent-side MCP.

<a id="jira-status-transitions"></a>
**Jira status transitions (app-side).** The MCP above is *agent-side* (it lives in launched Claude sessions). Crow itself also moves a Jira work item through its workflow at three points the app owns — and those run **headless** (Manager, batch, cron), where no agent session is available:

- **Session start → mapped In Progress** — `/crow-workspace` and `/crow-batch-workspace` transition the work item as the worktree is set up (previously a no-op for Jira, so tickets sat in Backlog — #529).
- **Mark in review → mapped In Review** and **mark done → mapped Done** — the session-row "Mark in review" / "Mark issue done" actions, and their `crow mark-in-review` / `crow mark-issue-done` verbs. Neither transition is automatic: nothing moves a board to In Review when a PR opens, so a session that never runs one of these leaves its ticket where it was (`crow resync-jira`, below, is the bulk repair).

Each transition resolves the target status name via the per-workspace **`jiraStatusMap`** (#523; default `Ready`→`To Do`, others verbatim — e.g. `In Progress`→`In Development` for SecurityScorecard), then calls the Jira Cloud REST API: it **fetches the issue's available transitions first** and only fires one that reaches the mapped status, so an unmapped or currently-unavailable status is a logged **no-op rather than an error**. It reuses the same **Settings → Automation → Jira (status fetch)** credential (`jiraCredential`, HTTP Basic) as the status-map "Fetch from Jira" button above; with no credential configured it falls back to `acli`. This path does **not** depend on the agent-side MCP.

**Re-sync stuck tickets.** To fix Jira tickets left in Backlog by sessions started before this existed, run:

```bash
crow resync-jira
```

It walks every Jira-backed session and transitions its ticket to the status implied by the Crow session state (`active`→In Progress, `inReview`→In Review, `completed`→Done). Each move goes through the same graceful-degrade path, so tickets already in the right status are no-ops. You can also move a single session's ticket explicitly:

```bash
crow transition-ticket --session <uuid> --to inProgress   # or inReview | done
```

### Auto-respond

PR #214 added two opt-in toggles that let Crow type a follow-up instruction into a session's Claude Code terminal when a PR signal arrives. Both are off by default — typing into a running terminal unprompted is intrusive.

- **Respond to "changes requested" reviews** — when a PR review requests changes, Crow types an instruction into the linked session's Claude Code terminal asking Claude to read the review and address each comment.
- **Respond to failed CI checks** — when CI checks transition to failure, Crow types an instruction asking Claude to investigate the logs and push a fix.
- **Re-request review once changes are addressed** (CROW-921, on by default) — the one auto-respond toggle that types nothing. When a changes-requested PR's fix has landed and nobody has been asked to look again, the daemon calls `gh pr edit --add-reviewer` itself for each reviewer whose latest review is `CHANGES_REQUESTED`. It also asks the approvers again when only a [stale approval](#when-an-approval-goes-stale-crow1973) holds a full-send PR.

All three read from `AutoRespondSettings` in `AppConfig`. The two prompt-typing toggles need the session to have an active Claude Code terminal for the instruction to land; the re-request one does not, which is the point.

#### Why the re-request is not a prompt

A changes-requested PR has three states, and the loop used to model only two:

| State                                                             | Action           |
| ------------------------------------------------------------------ | ---------------- |
| No commits since the review                                       | prompt the agent |
| Fix landed, **the blocking reviewer has not been re-requested**    | re-request       |
| The blocking reviewer has been re-requested                        | wait             |

The middle row is the one that was missing. The only thing that re-requested review was a sentence inside the changes-requested prompt — and that prompt is reachable only while the agent still *owes* a fix, so it could never fire once the fix landed. A PR fixed by any other path parked in `changesRequested` indefinitely: the host had already cleared the review request when the reviewer submitted, so the PR was invisible to the reviewer's queue and to Crow's `review-requested:@me` board alike (CROW-921).

Note the row labels say *the blocking reviewer*, not *anyone*. Review requests are per-reviewer and the host clears only the submitting reviewer's, so a PR routinely carries reviewer A's changes-requested verdict alongside reviewer B's still-pending original request. Reading "does this PR have any pending request" would call that "wait" and silence both halves of the loop for a PR whose findings nobody has addressed — the same dead-end, reintroduced for multi-reviewer PRs. The decision is therefore scoped to the reviewers who actually requested changes (`PRStatus.changesRequestedReviewerIsPending`).

Doing it from the daemon rather than through the agent is what makes it reliable — a one-line API call routed through an agent turn costs a full turn's tokens, can't be verified, and would re-inherit the terminal gate that caused the dead-end. The prompt hint stays as belt-and-braces; re-requesting a reviewer who is already requested is a host-side no-op.

#### When an approval goes stale (crow#1973)

A full-send merge counts only an approval of the PR's head commit (see [Merge modes](#merge-modes)). GitHub moves an approval to the new head after some updates and not after others. GitHub doesn't document the rule, so this is what we observed on our own PRs in December 2026, not a guarantee:

| Update since the approval | Approval on the new head |
| --- | --- |
| Clean: a rebase or a merge of the base with no conflict, Crow's own branch update included | carried over in 14 of 15 PRs |
| A rebase with conflicts to resolve, or new commits | carried over in 0 of 31 PRs |

When it isn't carried over, the merge gate reports `approval-stale`. Once that is the **only** thing holding the PR, the daemon re-requests review from everyone whose approval went stale, once per head. While checks run or the branch conflicts it waits, because another push may be coming. It never carries an approval across itself: a person looks again.

It asks nobody while the agent is busy, on a draft, on a review session's PR, or while a review request is already pending. That last check reads GitHub, so a restart of `crowd` neither loses a request that is still owed nor repeats one that is pending. If one approver has already approved the head, the gate passes and nobody is asked. An App's approval is skipped, since only people are asked. A failed request is tried again on later polls, 3 attempts in all for a head. Both counts live in memory: if a reviewer answers a request with only a comment and `crowd` then restarts, they are asked once more. The same **Re-request review once changes are addressed** setting turns it off.

Only a full-send session's PR gets this. Every other PR keeps GitHub's own review decision, which is what its merge follows.

#### At most two prompts per review (crow#1919)

An agent can be right to push nothing: it disputes a finding in a reply, or the review has only Greens. The PR then stays in the first row of the table, so Crow limits how often it asks. Each "changes requested" review gets one prompt, and one retry if the PR is still in that state after the 7-minute cooldown and the agent is idle, for an agent that stalled before it acted.

After the retry, Crow stops. Once the retry's own cooldown is over and the agent is idle, the session's row reads **Review needs you**, `list_stuck_sessions` lists it as `waiting_on_input`, and you get one **Agent Waiting** notification for that review. A later review starts the count again. Your own **Address Review** button is never limited and doesn't count.

The count is kept with the PR's link in `store.json`, so restarting `crowd` neither starts it again nor repeats the notification. Only a prompt that reached the agent, or that Crow holds for it, counts: one the SDK runtime keeps refusing is taken off the count when Crow drops it. While one is held (a usage limit, an exited agent), Crow neither repeats it nor gives up. Prompts for failing checks and failed self-reviews aren't part of this limit.

Two supporting details:

- **The commit anchor is the author date, not the committer date.** A rebase replays the feature commits with their committer date rewritten to ~now, which used to read as "the agent pushed a fix". Author dates survive a rebase, so a rebase-only advance no longer fires a no-op review round — or suppresses a genuine needs-refine. (`git commit --amend` and `cherry-pick` also preserve author dates, so an amend-delivered fix is indistinguishable from a rebase by dates alone; both failure directions are the safe one — Crow nudges the agent rather than pinging a reviewer.)
- **Every suppressed needs-refine evaluation is logged.** `crowd-automation.log` gets a `needs-refine: #N gated (reason=…, state=…, lastCR=…, lastCommit=…, reviewerReRequested=…, idle=…, cooldown=…)` line naming which gate held (`reason=prompt-limit` once Crow has stopped, `reason=prompt-queued` while a prompt is held), emitted when the reason changes and at most hourly otherwise. Previously only *firing* was logged, so a stuck PR left no trace at all. The auto-re-request watcher's own skip and failure lines share that limiter, and its retries are capped — the inputs to a re-request are fixed for the life of a round, so a failure that isn't transient never becomes one.

#### Behind-ness is measured, not inferred (#944)

**Rebase and resolve conflicts** used to decide "is this branch behind its base?" from one
GitHub field, `mergeStateStatus == "BEHIND"`. That field is *single-valued* — it reports the
highest-priority reason the merge button isn't green, not a set of flags — so a PR that is
behind base **and** anything else reports the other value. `BLOCKED` (a required review not
yet in) masks it, and so do `DIRTY`, `DRAFT`, and `UNKNOWN`.

`BLOCKED` is the expensive one, because it is the *normal* state of a PR waiting on its
reviewer — exactly the window in which a busy base drifts ahead. On a repo with GitHub's
"require branches to be up to date before merging" rule, the PR then stalled short of merge
until a human pressed **Update branch**. The rebase Crow could have done for free during
review was instead serialized behind approval.

Crow now treats `mergeStateStatus` as a *candidate filter* only — anything open and not
`CLEAN` is worth a look — and asks git the actual question
(`git rev-list --count origin/<branch>..origin/<base>`) before spending a provider API call.
Consequences worth knowing:

- **A PR that needs nothing is a cheap no-op**, logged once per head state as
  `no-op:already-on-base`, with no force-push and no "Branch rebased" notification. Such a
  head is re-probed when GitHub's view of it changes *or* every 15 minutes, whichever comes
  first. The clock is the load-bearing half: `mergeStateStatus` is single-valued, so
  `BLOCKED` outranks `BEHIND` and simply *stays* `BLOCKED` when the base drifts under a
  review-pending PR — and `headRefOid` doesn't move either. Without the interval, a PR first
  seen up-to-date would sit untouched until approval landed, which is the very
  serialization this change removes.
- **Drafts are still eligible**, as they have been since CROW-318 — a rebase only rewrites
  the session's own branch and can never merge. Drafts are where behind-ness was masked
  *permanently*, so this is where the change bites most.
- **Every open GitLab MR is now a candidate**, because the GitLab backend never populates
  `mergeStateStatus`. MRs do fall behind and nothing else handled them; the cost is one
  `git fetch` per head state.
- **The `crow:merge` hand-off is narrower.** Auto-rebase yields to auto-merge's
  `gh pr update-branch` only while auto-merge can still act. Before, the yield was
  unconditional, so once auto-merge burned its one-shot per-head attempt and gave up,
  *nobody* brought the branch up to date.

#### PRs auto-rebase leaves alone (crow#1972)

After each merge, every other open PR is behind. Auto-rebase used to push all of them, and
each push restarts that PR's CI, so on a repo that runs its full suite on `ci:full` a PR
nobody was about to merge ran it again and again. A PR that is **only behind**, with no
conflict, is now left alone when either is true:

| The PR | Log reason |
|---|---|
| Its session is **full-stop**, set on it or the default for a session with no ticket ([merge modes](#merge-modes)) | `skipped:full-stop-behind-only` |
| Its base branch doesn't require up-to-date branches, and the PR isn't set to merge | `skipped:up-to-date-not-required` |

What doesn't change:

- **A conflict is always acted on**, whatever the mode or the base: rebased, or handed to the
  agent. When GitHub hasn't worked out whether there is one (`UNKNOWN`, common just after a
  merge, and always on GitLab), Crow asks git with `git merge-tree`. If git can't say either
  (it needs 2.38), the PR is updated as before and the log says `conflict-check inconclusive`.
- **A failed `git fetch` is still a failure.** Crow leaves a PR alone only once git has said it
  is behind. Otherwise the attempt runs, retries and can raise **Rebase Stuck**, as before.
- **A PR set to merge is updated as before**: a full-send session's, or one with
  `crow:merge`. A full-stop session's PR waits even with the label, which Crow takes off.
- **An old PR still goes to [`/crow-modernize`](#old-prs-go-to-crow-modernize-crow1811)**,
  full-stop or not: that check comes first. If the agent's answer still lacks the base's
  commits, the new head is then left alone by the rules above.

"Requires up-to-date branches" is GitHub's setting of that name, in a ruleset or in classic
branch protection, read at most every 15 minutes per base branch. GitHub also reports `BEHIND`
only when it is on. If Crow can't read it (classic protection is visible only to
administrators, and GitLab isn't asked), PRs are updated as before, and the log says so. A read
that failed is tried again after a minute.

A PR left alone gets no chip and no notification. Crow looks at it again on the next poll
after GitHub reports a conflict or its session's mode or label changes, and otherwise every 15
minutes. A look that fails, such as on a network error, doesn't stop the next one. To update one yourself, press **Update branch** on GitHub.

#### A wedged branch now says so

`rebaseOntoBase` refuses to force-push a worktree that is ahead of, or diverged from,
`origin/<branch>` — a force-push there would publish unpushed work or revert remote commits.
That refusal used to back off on an exponential delay capped at 15 minutes and then repeat
forever, in silence: the only trace was `deferred:out-of-sync-diverged` in
`crowd-automation.log`, and the PR pill rendered as fully green because `mergeStateStatus`
never reaches the web at all.

After five consecutive deferrals of the same reason — the point at which the backoff has
saturated, so ~30 minutes and four failed retries in — the session card grows a **⟲** chip
(orange while waiting, red once stuck) carrying a sentence that names the fix, and a
**Rebase Stuck** notification fires once per PR and reason.

Escalating is *not* giving up: Crow keeps retrying at the cap, so whatever you do to
reconcile the branch is picked up on the next cycle. Crow deliberately does **not** try to
self-heal a diverged worktree — by definition it holds commits `origin` doesn't, and any
automated reset would destroy them — and, unlike the conflict path, it does not hand off to
the agent, for the same reason.

#### Repos that track `.claude/settings.local.json` (CROW-1785)

Crow writes each session's hooks, `CROW_SESSION_ID`, gateway headers and attribution
into `.claude/settings.local.json` in the worktree. Most repos ignore that file. In a
repo that tracks it, Crow's writes showed up as an uncommitted change, so every
auto-rebase stopped with a dirty worktree and the PR went **Rebase Stuck**. An agent's
`git add -A` could also commit the gateway key, and a committed copy handed every later
worktree a dead `Crow-Session` id.

Crow now hides its own writes from git in that one file:

- **`crow add-worktree` and every agent launch** (the shared pre-launch gate, so every
  launch path) in a work or job session set git's
  `skip-worktree` bit on the file when the repo tracks it. `git status` no longer lists
  it, `git add -A` and `git commit -a` leave it alone, and even an explicit
  `git add -f` refuses it. The bit lives in the worktree's own index; nothing is pushed.
  `add-worktree` returns a `warning` saying so, and `setup.sh` logs it.
- **The dirty-worktree check ignores Crow's unstaged edit to the file** (a worktree made
  before the bit existed). A *staged* change to it still counts as dirty: someone meant
  to commit it.
- **When the update has to write the committed file** (the base, or a teammate's push
  to the PR branch, edited it, or a rebase replays a branch commit that touches it), Crow sets Crow's copy aside, rebases or merges, and puts
  it back owner-only (0600, since it can hold the gateway key) with the bit set. Without that, git stops with "would be overwritten". In the
  usual case, where the update doesn't touch the file, nothing is set aside.

The real fix belongs in the repo: move shared settings into `.claude/settings.json`, run
`git rm --cached .claude/settings.local.json`, and add `.claude/settings.local.json` to
`.gitignore`. Until then, an agent's own `git pull --rebase` or branch switch stops with
the same "would be overwritten" when the other side changed the file; run
`git update-index --no-skip-worktree .claude/settings.local.json`, set your copy aside,
and retry.

#### One conflict hand-off per head (CROW-1453)

When a rebase stops on conflicts, Crow types the **Rebase & Fix Conflicts** prompt into the
session once for that PR head. The record of that hand-off is saved beside the session's PR
link in `store.json`, not just in the daemon's memory. Before this change, three things could
make Crow forget it and re-send the same prompt for a head that hadn't moved:

- **A `crowd` restart.** The record lived only in memory.
- **A board poll that omitted the PR.** Each poll pruned the record to the PRs in *that*
  poll, so a partial fetch dropped it and the next full poll prompted again.
- **The 15-minute "already on base" re-check.** A head that was first seen up to date and
  later conflicted was re-armed by the re-check every 15 minutes.

An agent that couldn't resolve the conflict (an approved PR, or a `git fetch` that kept
failing) then answered "nothing has changed" to the same prompt hundreds of times, each reply
a full turn on a long conversation.

Crow now sends **at most two** conflict prompts per head. If a third conflict hand-off comes
up for the same head, it doesn't prompt. Instead the session card gets the red **⟲** chip
(`conflicts-unresolved`) and the **Rebase Stuck** notification fires once. The record is
cleared, and the count starts again, when:

- the PR's head commit changes;
- the PR merges or closes;
- you click **Rebase & Fix Conflicts** (or run `crow quick-action --action fixConflicts`);
- you turn **Rebase and resolve conflicts** off.

`crowd-automation.log` shows `skipped:conflicts-already-handed-off` when a poll would have
re-sent a known conflict, and the conflict line now carries `prompt N/2 for this head`.

#### Old PRs go to `/crow-modernize` (crow#1811)

A clean rebase doesn't prove an old PR still belongs. A PR that sat for weeks can rebase
without a conflict and pass CI onto a base where its problem was already solved, its code
moved, or a second way to do the same thing landed. Auto-rebase used to update it anyway.

Now, after the Crow-authorship check and before it rebases or merges anything, auto-rebase
asks how long the PR has gone without its base's newer commits. It measures from the oldest
commit on `origin/<base>`'s first-parent line that the PR head doesn't have, read from the
refs the behind-check just fetched. When that is more than
`autoRespond.modernizeAfterDays` (default **7**):

- **Crow doesn't update the branch.** It types one prompt into the session asking the agent
  to run `/crow-modernize <pr-url> --strategy rebase|merge`. The skill reads the PR's goal,
  reviews and diff, and what landed on the base since. Its report leads with:
  - **MODERNIZE**: update the branch the way the session's PR update strategy says.
    With `rebase`, rebase, read `git range-diff`, and push with `--force-with-lease`
    against the head it started from. With `merge`, or when the base was already merged into
    the branch, merge the base in and push normally.
  - **REWORK**: explain the smallest rewrite, and stop. Nothing is pushed.
  - **CLOSE**: cite the evidence, and stop. The PR stays open until you say otherwise.
- **Once per PR.** The hand-off is saved beside the PR link in `store.json`, like the
  conflict hand-off below, so a restart or a partial poll doesn't send it again. While it
  names the current head, auto-rebase leaves the PR alone. The PR pill shows the orange
  **⟲** chip ("Rebase waiting", reason `waiting-on-modernize`), and it raises no
  **Rebase Stuck** notification.
- **Only once the agent has it.** If the agent can't take the prompt yet (it exited, or is
  at its usage limit), Crow holds the prompt and the chip says Crow *will* ask. Held
  prompts live in memory: if one is lost before it reaches the agent, such as in a `crowd`
  restart, the next poll hands the head off again. If there is no agent terminal at all,
  nothing waits on it: auto-rebase retries with backoff (reason `modernize-prompt-not-sent`)
  and, after five tries, raises **Rebase Stuck**.
- **A new commit resumes auto-rebase.** Once the agent was asked, the branch's next head is
  its answer, a MODERNIZE push or work pushed after REWORK, and auto-rebase treats it as
  usual without asking again (a PR that is only behind may be
  [left alone](#prs-auto-rebase-leaves-alone-crow1972)). When the branch is on its base, the hand-off is finished: if
  the PR later goes longer than the limit without its base's commits again, Crow asks again.
  The record is also cleared when the PR merges or closes, or when you turn the check or
  **Rebase and resolve conflicts** off.
- **Same-repository PRs only.** A fork PR is updated as before (see the fork section below):
  `/crow-modernize` records and pushes the branch on `origin`, where a fork's head isn't.

The age is measured from the first base commit the PR lacks, not from the merge-base's own
date. A base that sat quiet for weeks would otherwise make a PR branched yesterday look weeks
old the moment the base moved again.

`crowd-automation.log` shows `modernize-handoff` when Crow hands a head off, then a
`modernize prompt sent` (or `held: …`, or `not sent: …`) line, and
`skipped:waiting-on-modernize` on the polls after. A later head of a PR the agent was asked
about logs `modernize already asked for this PR`. If git can't answer, the log says
`modernize-check inconclusive, updating anyway` and the PR is updated as before.

Set it with `crow automation set --modernize-after-days N` or in Settings → Automation.
`0` turns the check off. Other paths that bring a PR up to date mechanically are unchanged:
auto-merge's **Update branch** on a `crow:merge` PR, the CI queue's update before `ci:full`,
and the **Rebase & Fix Conflicts** button.

#### PRs opened from a fork (#1590)

Auto-rebase used to assume a PR's head branch lives on `origin`. For a PR opened from a fork
it doesn't, so every attempt failed `git fetch origin <base> <branch>`, used up the three
retries, and raised **Rebase Stuck** on a PR with nothing wrong with it, again after every push.

Crow now reads where the head lives (`isCrossRepository` and `headRepository` on GitHub,
`source_project_id != target_project_id` on GitLab) and, for a fork PR:

- **Rebases only when GitHub says the base requires it**: `mergeable == CONFLICTING` or
  `mergeStateStatus == BEHIND`. Each force-push to someone else's repository restarts its CI
  and, for a first-time contributor, asks a maintainer to approve the workflows again, so a
  fork PR that is `BLOCKED` + `MERGEABLE` is left alone even when `main` has moved. The log
  shows `skipped:fork-pr-rebase-not-required` once per head and GitHub state.
- **Fetches the head from the fork, by URL.** No remote is added to your worktree: the head
  is fetched into `refs/crow/fork-heads/<branch>`, and the base still comes from `origin`.
  When `origin` uses SSH on the same host, the fork is fetched and pushed over SSH too. An
  SSH host alias (`git@github.com-work:…`) doesn't match, so that fork uses its HTTPS URL
  and needs HTTPS credentials to push.
- **Pushes to the fork, never to `origin`**, as `HEAD:refs/heads/<branch>` with an explicit
  lease, `--force-with-lease=refs/heads/<branch>:<fetched head>`. If the PR reports a different
  head than the fork serves, nothing is rewritten.

Two outcomes are now a one-line skip rather than a failure, for fork and same-repo PRs alike:
they don't count toward the retry budget and never raise **Rebase Stuck**.

- `skipped:head-ref-missing`: the branch doesn't exist on the remote that should hold it
  (`git ls-remote --exit-code` says so; an unreachable remote still retries as before).
- `skipped:push-not-permitted`: the host said the push isn't yours to make (GitHub's
  `Permission to … denied`, GitLab's `You are not allowed to push`), as when the fork isn't
  yours. The local branch is reset to the head it was rebased from. A bare HTTP 403, such as
  a SAML SSO authorization GitHub wants renewed, is not this: it retries like any other auth
  failure.

A fork PR whose head repository is unknown (a deleted fork, or any GitLab fork MR, whose
source project comes only as an id) logs `skipped:fork-head-repository-unknown`, whatever
its merge state.

### Context compaction

Off by default. Types `/compact` into a large, idle Claude Code session shortly before its prompt cache expires, so a later resume writes a small cache instead of rebuilding a large one. It never sends while the agent is working or waiting on you, or while the prompt holds unsent text. Compaction keeps a summary, not the conversation, so the agent loses detail. The rules, settings and trade-off are in [Context size and compaction](context-compaction.md) (CROW-1493).

### Auto-launch workspaces

PR #312 gated the existing `crow:auto` label automation behind a single opt-in toggle. Off by default — typing `/crow-workspace` into the Manager terminal without an explicit opt-in is intrusive, and matches the precedent set by `crow:merge` auto-merge (#299).

- **Auto-launch workspaces for `crow:auto` labeled issues** — when on, Crow watches assigned open issues each polling cycle. If one carries the `crow:auto` label, Crow sends `/crow-workspace --unattended <issue-url>` to the Manager terminal (or to an `auto-dispatch` Manager when the primary is cold and large, see #211 below) and strips the label so the trigger is one-shot. A `crow:explore` label on the same watcher sends `/crow-workspace --explore --unattended <issue-url>` instead (read/explain seed, no In Progress board move, no PR). `--unattended` (#1608) is there because nobody is at the Manager when a label starts a session: the session embeds only comments from the repo's owners, members and collaborators (GitHub's `authorAssociation`), the signed-in user, and the issue's (or an existing PR's) own author, who can rewrite the body anyway. It shows a withheld line for each other comment, and is told to re-fetch comments and reviews only through filtered commands. The Manager that writes the prompt reads them through the same filter, which returns an outsider's comment as its login and association with no body (#1689), so a comment someone outside the repo posts after the label goes on reaches neither the prompt nor the Manager. The board's own buttons and `crow work-on-issue` are attended and embed every comment, as before. If both labels are present, `crow:auto` wins and both are stripped. While off, the labels are intentionally left in place so a later opt-in still picks up the issue. Requires Crow (and the Manager) to be running.

Backed by `AppConfig.autoCreateWatcherEnabled`. Issues in `excludeTicketRepos` are filtered before the toggle is consulted, so they remain ignored regardless of the setting.

### Deterministic dispatch (experimental)

Off by default (crow#1804, epic #1802). While it is on, every ticket URL dispatch runs `crowd`'s deterministic [`crow start-work`](cli-reference.md#crow-start-work) instead of typing `/crow-workspace` into the primary Manager. No LLM sets the session up, and nothing new reaches the primary's conversation. The entry points:

- the Ticket board's **Start Working** and **Start Exploring**, single and batch, and their verbs (`crow work-on-issue`, `explore-issue`, `batch-work-on-issues`, `batch-explore-issues`);
- Scratch **Work** (`crow todo work`);
- MCP `start_work`, which keeps its rate limit (3 an hour per grant) and its audit line, whose outcome is `dispatched` instead of `typed`;
- the `crow:auto` / `crow:explore` watcher above, always `--unattended`. The cold-primary routing to `auto-dispatch` Managers (#211 below) is skipped.

Each call answers once its dispatch has started, because `setup.sh` can take longer than a client waits: `"route":"start-work"` and a `status` of `dispatched` (or `already_dispatching` when the same URL is already being set up). A batch answers with one `results` row per URL. At most three `start-work` runs go at once, across every entry point. Each dispatch writes one `crowd-automation.log` line (`dispatch <origin> <url>: ok <session> (<name>)` or `: error <step>: <message>`, plus `cloned <path>` when the repo [had no clone](cli-reference.md#crow-start-work) and it made one), and a created session sends **Auto-Workspace Created**, naming it. A failure gets a Manager of its own (#1806), described next.

**When `start-work` fails** (any error it returns: the known ones are retried inside it), the primary Manager is never the fallback. Crow opens a fresh extra Manager, `setup <repo>-<number>`, the way `crow create-manager --prompt-file` does. Its brief has the URL, `start-work`'s error JSON (`step`, `message`, `partial`), and an instruction to finish with `/crow-workspace`'s full flow, passing `--session-id` when `partial.session_id` shows a session was already created. A label dispatch's fallback runs the skill `--unattended` too. The Manager is tagged with the ticket's workspace: the one `start-work` resolved (`partial.workspace`), else the one that claims the repo, else `defaults.managerWorkspace`. The log line ends `→ fallback Manager <id> (<name>)`, and the failure notification opens that Manager.

- **No workspace at all.** When none of those resolves, no session is created. The ticket's row on the Ticket board says where setup stopped and why there's no session, and a notification says the same. Set `crow defaults set --manager-workspace NAME` to give every unplaced ticket a fallback.
- **Already set up.** A `resolve_names` failure (the worktree exists, or another start is setting it up) opens no Manager, because it would collide. It gets the row and the notification.

The row shows a failed dispatch until the next dispatch of the same URL or a `crowd` restart, and only while no session is linked to the ticket. **Start Working** stays on it, and a fallback Manager gets a **Go to** button. `crow list-tickets` carries the same thing as `dispatch_error` (`step`, `message`, `fallback_manager_id`, `fallback_manager_name`, `no_fallback_reason`, `at`). See [ADR 0041](adr/0041-deterministic-dispatch-primary-manager-not-a-target.md).

`/crow-workspace` with one ticket URL is a thin wrapper over the same code: it runs `crow start-work`, reports the result, and on success makes no `gh` call of its own. It runs its full LLM flow only when `start-work` fails, or when a fallback Manager's brief says it already did. `/crow-batch-workspace` runs one `start-work` per ticket URL. Natural-language and multi-repo asks keep the full flow.

**The primary Manager is locked while it is on** (crow#1805). Its tab in the web UI (the **Manager** pill, or a link to `#/sessions/<primary>`) doesn't open its terminal: it shows a read-only **dispatch log**, newest first, with each URL, when it finished, where it came from (board, `crow:auto`, `crow:explore`, Scratch, MCP), and the session it created (linked) or the step that failed, with the fallback Manager it was handed to (#1806) or why there is none. A note says the flag is on and how to turn it off. The same log is `crow dispatch-log`; crowd keeps the last 200 entries in `~/.local/share/crow/dispatch-log.json`, across restarts. Nothing automated reaches the primary, and each of these is refused with an error that names the flag:

- `crow send` and MCP `send_prompt` to it;
- Manager jobs aimed at it: refused when saved (`crow job add` / `edit --manager`), and an existing job's run, scheduled or manual, is skipped with a run record saying why;
- Scratch `todo link` to it, and `todo talk`, Explore or Ticket on an item linked to it;
- auto-compact's `/compact` paste (it is left out);
- `crow launch-agent`, `restart-manager`, `recreate-terminal` and `handoff-agent` on it.

The agent itself keeps running: nothing stops, compacts or deletes its conversation. Turn the flag off and the tab opens its terminal again, with the conversation intact.

Backed by `AppConfig.deterministicDispatch.enabled`. Set it in **Settings → Experimental → Deterministic dispatch** or with `crow automation set --deterministic-dispatch true|false`. Turning it off restores the Manager path at once.

### Auto kick-off

Off by default (#1608). When on, each round of the [backlog brief](../skills/crow-backlog-brief/SKILL.md) labels `crow:auto` on up to `dailyLimit` tickets in any 24 hours that pass the brief's written litmus, and the watcher above starts their work sessions. Every other ticket still goes to the operator as a card. The litmus, approved by the founders, is in the skill under **Phase 2b → The litmus**. In short: a diagnosed ticket that meets the [ticket standard](ticket-standard.md), labelled `triaged`, at `high` confidence, shaped as one ticket or a wave-1 sub-ticket, with no `security`, `migration` or `breaking` label, not assigned to someone else, written and commented on only by the operator or the repo's owners, members and collaborators, nothing in flight, and a study that agrees. A ticket filed from outside never starts on its own, even once it is triaged, because its author can still rewrite it.

- **Needs the watcher.** The label only starts a session while **Auto-launch workspaces** is on, so the brief labels nothing while it is off and says so on its page. The watcher only sees issues assigned to the account `gh` is signed in as, so the brief assigns its operator to an unassigned ticket before labelling it, and labels nothing when `gh` is signed in as someone else. It never labels a ticket in a repo that `excludeTicketRepos` hides from the watcher.
- **Re-checked before labelling.** The brief re-reads each ticket on GitHub (its labels, author, commenters and the open PRs that would close it, plus any open PR in a configured repo that names it) and runs the litmus again right before it adds the label. It holds a lock so two briefs can't spend the same limit.
- **Memory-gated.** Like the brief's own kickoffs, it labels nothing while free memory is under `kickoff.min_free_pct`, and at most `kickoff.wave_size` in one round, since the watcher starts every label in one poll.
- **Logged.** Each label, with its round, reason and the litmus it passed, goes on the brief's page (**Started automatically**) and to `{devRoot}/.claude/backlog-brief/auto-kickoff.jsonl`. The 24-hour limit counts that log, across every brief.
- **Off leaves the rest alone.** Turning it off stops the labelling and nothing else.

Backed by `AppConfig.autoKickoff` (`enabled`, `dailyLimit`, default 3, 1–25). `crow automation set --auto-kickoff-enabled true --auto-kickoff-daily-limit 3`. Crow itself never applies the label; the brief does.

### Review in progress

When a Crow review session starts, the daemon can add a `crow:reviewing` label to that PR and remove it when the review ends (completes, is deleted, or is reaped). Off by default. Other Crows read the label's latest timeline actor and show "being reviewed by @x" on the author's PR row and on the review board. The review clone never writes the label. A reviewer without permission to label the repo gets no label; the review still starts. A re-review keeps the label across the handoff. Only the viewer who last added the label removes it, so one reviewer's Crow doesn't clear the label while someone else is still reviewing.

Backed by `AppConfig.reviewInProgressLabelEnabled`. `crow automation set --review-in-progress-label true`.

### Reviewing your own PRs

GitHub refuses an approval or a change request from a PR's author (CROW-1766), so a Crow review of a PR your own `gh` account wrote can't post a verdict. List the repo in a workspace's `selfReviewRepos` (**Settings → Workspaces → Self-review repos**, or `crow workspace edit --workspace <name> --self-review-repo owner/repo`) and such a review posts its body as a comment review instead, and records the verdict as the `crow/review` commit status on the commit it read: `pending` while it runs, then `success` for Approve or `failure` for Request Changes. A commit pushed during the review gets no `crow/review` from it. See [`crow review post`](cli-reference.md#crow-review-post).

**In any other repo Crow never starts a review of your own PR** (crow#1916), whoever asks: `crow start-review`, the Reviews board, an agent's MCP `start_review`. The kickoff compares the PR's author with the account `gh` is signed in as, and refuses before it creates a session, clones, labels the PR or counts a round. It refuses too when it can't read the author or the account. `crow start-review` exits non-zero with the reason, and `crowd-automation.log` has it as `[ReviewKickoff] error`. A work, review or job session can't change `selfReviewRepos` through `crow workspace add` or `edit`; Settings, your own terminal and Manager sessions can.

In a listed repo Crow also starts those reviews and acts on them (CROW-1767):

- **Kickoff.** Each poll, every open, non-draft PR that one of your live work sessions opened, in a listed repo, gets a review session for its head commit. Nobody is asked to review: GitHub never lists your own PR under `review-requested:@me`, so the kickoff reads the viewer's own PRs instead. It runs through the same queue and round logic as a requested review, so a head is reviewed once, and a push retires the old round and starts a new one on the new head. A head that already has a `crow/review` verdict isn't reviewed again, even after a daemon restart. The `autoReviewRepos` list isn't involved, and the review board's groups are unchanged.
- **Merge gate.** For a `crow:merge` PR in a repo that is also on a `mergeWithoutReviewRepos` list, the direct merge (see [Auto-merge](#auto-merge)) also requires the head's `crow/review` to be `success`. A missing, pending, failing or errored status (the review stopped before a verdict) holds it, and the ⛙ chip says which: no review has reported on the commit yet, the review is still running, or it requested changes. A PR a human approved merges as before. A repo that allows GitHub auto-merge leaves the gates to GitHub, so there `crow/review` holds the merge only if branch protection requires it, or if the workspace turns on the hold below.
- **Holding merges whatever GitHub reports** (crow#1896). GitHub's API can report auto-merge as allowed for a repo that can't use it or can't require a check, such as a private repo on the Free plan. There `gh pr merge --auto` has nothing to wait for and may merge a labeled PR before its review finishes. Turn on a workspace's `holdMergeForSelfReview` (**Settings → Workspaces → Hold merges in self-review repos**, or `crow workspace edit --workspace <name> --hold-merge-for-self-review true`) and, in that workspace's own `selfReviewRepos`, Crow holds every `crow:merge` PR on [the merge gate](#the-merge-gate) itself and never runs `--auto`. The ⛙ chip and the log (`merge-gate-hold`) say what it waits on, and each poll checks again. When the gate passes, Crow squash-merges exactly the head it checked (`--match-head-commit`), so a push after the review passed is held until the new head passes. The review rule is the usual one: an `APPROVED` review decision passes it, and for `crow/review` alone to pass it the repo must also be on a `mergeWithoutReviewRepos` list. Off by default. A change takes effect on the next poll, with no restart. It doesn't undo auto-merge that Crow already armed on a PR; turn that off on GitHub.
- **Auto-respond.** When `crow/review` turns `failure`, the work session gets a changes-requested prompt pointing at the review comment, behind the same **Respond to changes requested** toggle. Its next push gets a fresh review. A failing `crow/review` doesn't also count as a failing check, so **Respond to failed checks** stays quiet about it.
- **Round close.** A requested review's round ends when you submit an approval or a change request, but a self-review can only post a comment review, and a comment review never ends a round (CROW-945). So for your own PR in a listed repo, the round ends when `crow/review` turns `success` or `failure` (CROW-1770): the next poll completes the review session, removes `crow:reviewing`, and takes the PR out of the review board's **In review** group. Only a verdict on the commit that session reviewed counts, and only one set after the session started, so an earlier round's verdict on the same commit doesn't close a review you start again by hand. A `pending` or missing `crow/review` leaves the round open. A push during the review leaves it to the kickoff, which retires the round and reviews the new head. Someone else's PR in a listed repo, and any PR outside one, is unchanged: a review requested of you ends on your own approval or change request, never on the author's `crow/review`, and a comment review still leaves the round open.
- **A review whose checkout is deleted** (crow#1921) can't finish. The next poll marks its session failed (a red **Review failed** badge and a `reviewFailed` notification), completes it so a new round can start, and changes a `crow/review` your account left `pending` to `error`. An errored status holds a merge like a missing one and asks for no changes. An automatic review of that head starts again once by itself.
- **Review sessions never merge.** The auto-merge watcher skips review sessions, as auto-rebase already did. A self-review session shares its PR with the work session that wrote it.

### Cross-model review

A review by the model family that wrote the code shares its blind spots. Turn on a workspace's `crossModelReview` (**Settings → Workspaces → Reviewer → Cross-model review**, or `crow workspace edit --workspace <name> --cross-model-review true`) and Crow picks each PR's reviewer from the agent of the work session that opened it (crow#1816): Codex reviews a Claude Code session's PR, and Claude Code reviews a Codex session's PR. The workspace that counts is the work session's own. A PR with no local work session (somebody else's), or whose session runs another agent, gets the review agent from **Settings → General → Agent for reviews**, as before. So does a PR whose counterpart can't launch on this machine (Codex not installed, say): the log says `[ReviewAgent] … can't launch here`. With the setting off nothing changes.

Both agents get the same `crow-review-pr` brief and verdict format: Codex reads the skill inlined into its prompt. A Codex review runs in a terminal, because only Claude Code reviews run on the SDK runtime.

### Review rounds and the growth note

Crow starts a review round for each new head, however many a PR has had: nothing caps them (crow#1917). A round is a review session Crow starts, for a requested review in an `autoReviewRepos` repo, a self-review in a `selfReviewRepos` repo, an agent's MCP `start_review`, or one you start by hand. Crow counts them and passes the number to the review as `--round N`. It keeps the count on the PR's links in `store.json` and in a per-PR record there that outlives the sessions, so neither a restart nor the retention reaper (`cleanup.retentionHours`) resets it. The per-PR record is dropped 90 days after Crow last started a round on the PR, so `store.json` doesn't grow forever; once the reaper has deleted every session that links the PR too, a PR Crow comes back to after that starts its count over.

- **Growth note.** Each round Crow reads the PR's diff size (lines added plus deleted against the merge-base, as GitHub reports it and `git diff --shortstat` counts it) and records it the first time as the baseline, on the same ledger as the count. When the diff has grown more than 25% (and by at least 40 lines) since then, Crow passes `--growth-note`, and the review body says so in one line under **Diff growth**. It is only a note: the verdict follows the findings and the workspace's blocking severities, whatever the size (crow#1937). The log says `[ReviewKickoff] growthNote`. The review gets `--diff` and `--baseline` too. Nothing is read from the PR body. A PR whose first rounds ran before Crow recorded sizes takes its baseline from the first round Crow measures. No later round moves the baseline, whoever starts it.
- **The review line.** After each round the `crow-review-pr` skill runs [`crow review line`](cli-reference.md#crow-review-line), which keeps one marked line in the PR body with the reviewer agent, round N, the diff size, the baseline, the verdict and, when the diff has grown past the threshold, "growth note". The line is for people; Crow never reads it back.

### Auto-merge

PR #299 added a single toggle that lets Crow enable GitHub's native auto-merge on Crow-authored PRs carrying the `crow:merge` label. Off by default.

- **Enable `crow:merge` auto-merge for Crow-authored PRs** — when on, Crow watches each session's linked PR. If it sees the `crow:merge` label, the commits include a `Crow-Session: <uuid>` trailer matching a known Crow session, and the PR is not in `CONFLICTING`/`CHANGES_REQUESTED`/draft state, Crow runs `gh pr merge --auto --squash --delete-branch`. GitHub holds the merge server-side until required reviews and checks pass; Crow only enables it once per PR (idempotent via `Session.autoMergeEnabledAt`).

Backed by `AppConfig.autoMergeWatcherEnabled`. Hand-written PRs without the Crow trailer are ignored even when labeled. Crow lazily creates the `crow:merge` label in the repo on first observation so repo owners don't need to pre-seed it.

**The label is a request, not an action** (#888). Applying it — via the session menu, `crow add-merge-label`, or GitHub itself — does not merge anything on its own; the watcher decides. When the watcher can't act, it now says so instead of only writing to `crowd-automation.log`:

- The session's PR pill carries a tinted ⛙ chip — green (auto-merge enabled, waiting on GitHub), purple (Crow merged it directly), orange (will retry), red (permanently blocked), grey (the watcher is off) — with the full reason in its tooltip and `aria-label`. The chip appears only on PRs that actually asked for auto-merge: a PR Crow has never seen carrying `crow:merge`, and has never armed, is left alone rather than described in auto-merge vocabulary it never earned.
- A permanent block also fires an **Auto-Merge Blocked** notification, once per PR rather than once per poll.
- `crow add-merge-label` still applies the label and still returns `ok: true`, but adds a `warning` field when the label can't lead to a merge.
- A block is remembered until `crowd` restarts, so fixing the cause doesn't by itself bring the PR back. Once you've fixed it, `crow retry-auto-merge --session <uuid>` (or `retry_auto_merge` over MCP, scope `sessions:status`) clears what the watcher remembers about that PR and re-evaluates it at once, with every gate re-run on a fresh fetch (CROW-1793).
- When the repo has GitHub's **Allow auto-merge** setting off, `gh pr merge --auto` can never succeed. Crow reads `Repository.autoMergeAllowed` from the same GraphQL fetch it already makes, so it knows this before attempting the mutation, and **falls back to a direct squash merge** (`gh pr merge --squash --delete-branch`) when the PR is OPEN, non-draft, `CLEAN`, `MERGEABLE`, checks `SUCCESS`, `APPROVED` (or, for an opted-in repo, unreviewed; see the next item), and Crow-authored. Anything short of that is reported as blocked rather than merged — a direct merge has no server-side gate, so every check GitHub would have enforced is re-checked first.
- **Merging without a review** (CROW-1763). A repo nobody reviews reports an empty `reviewDecision`, so by default the fallback never merges there: the PR sits with the ⛙ chip saying Crow is waiting for an approval, and once the PR is green the chip names the command that opts the repo in. To opt a repo in, list it in its workspace's `mergeWithoutReviewRepos`, from **Settings → Workspaces → Merge without review** or with `crow workspace edit --workspace <name> --merge-without-review-repo owner/repo` (repeatable, and it replaces the whole list). Entries use the same `owner/*` glob syntax as `autoReviewRepos` and match the PR's base repo, case-insensitively; a repo listed in any workspace counts. For a listed repo the fallback also accepts an empty `reviewDecision`, and only the review gate changes: `CHANGES_REQUESTED` and `REVIEW_REQUIRED` still refuse, so does any latest review that requests changes, and so does **any pending review request**: GitHub hides a change request from `latestReviews` once its author is re-requested, so Crow can't tell that apart from a fresh request, and a repo that merges without review shouldn't be asking for one. Crow only takes this path on a PR record whose reviews it actually fetched (the board's viewer-PR query), never on the lighter stale-PR record. The label, Crow-Session trailer, open, non-draft, `CLEAN`, `MERGEABLE` and checks `SUCCESS` gates all stay. It also requires at least one check to have reported, because a repo without branch protection has nothing that says which checks matter. For a repo that allows GitHub auto-merge, the list changes nothing about how the watcher merges (the CI queue still reads it, see [The merge gate](#the-merge-gate)): there `gh pr merge --auto` leaves review requirements to GitHub's branch protection. The exception is a self-review repo whose workspace turns on `holdMergeForSelfReview` (crow#1896). If the repo is also on a `selfReviewRepos` list, an unreviewed PR also needs its head's `crow/review` to be `success` (CROW-1767, see [Reviewing your own PRs](#reviewing-your-own-prs)).

### The merge gate

The rule above (open, not a draft, `crow:merge`, `MERGEABLE`, checks `SUCCESS`, `CLEAN`, and the review rule with its merge-without-review and self-review relaxations) is written once, as `MergeGate` in CrowEngine (crow#1817). The watcher's direct merge, the operator's **Merge PR** and the CI queue (`/crow-ci-queue`) all ask it, and [`crow merge-gate --pr <url>`](cli-reference.md#merge-modes-crow-merge-gate-crow-set-autonomy-crow-mark-wip) prints its answer, `{pass, reasons}`, without writing anything.

Each caller keeps its own approval rule. The watcher and the CI queue count `reviewDecision == APPROVED`. **Merge PR** counts the board's rule, so an approving latest review also counts in a repo that requires none. **The CI queue** and `crow merge-gate` follow the repo's `mergeWithoutReviewRepos` and `selfReviewRepos` lists whether the `session.autonomy` trial flag is on or off (crow#1909): an unreviewed PR in a listed repo counts as ready for `ci:full` on the watcher's conditions. Otherwise the queue would wait for an approval that GitHub never records on a self-reviewed PR. `crow merge-gate` applies the lists even in a repo where GitHub's auto-merge is allowed and does the merging. With the flag on, two more answers change:

- **Merge PR** in a repo on a `mergeWithoutReviewRepos` list merges a green PR with an empty review decision, on the watcher's conditions (a check ran, no change request stands, no review request is pending, and a passing `crow/review` in a `selfReviewRepos` repo). With the flag off, it refuses for want of an approval.
- **A full-send session's PR** is judged on the unattended rule by every automated reader: the watcher's hold and its direct merge, `crow merge-gate` and both CI queues. Its merge is held on that rule (see [Merge modes](#merge-modes)), so they all give the watcher's answer. Like the board's rule, it counts an approving latest review while GitHub's review decision stays empty, as in a repo that requires no review. Unlike it, it counts only an approval given on the PR's head commit (`approval-stale` otherwise), and none while a review request is pending (`review-request-pending`): GitHub hides a change request from the latest reviews once its author is re-requested. **Merge PR** keeps the board's rule for it, since a person pressing it is the step the unattended rule stands in for. Any other session's PR keeps its caller's rule.

### Merge modes

A work session can be **full-send** or **full-stop** (crow#1817, behind the `session.autonomy` trial flag: `crow flag on session.autonomy`, or `--session <uuid>` for one session). crowd enforces the mode, and the agent only judges what counts as pushback.

- **Full-stop**: Crow never merges the PR. `crow add-merge-label` and the web menu's label item are refused, naming the mode. The watcher skips the session with the `full-stop` skip reason, and its chip says why. The operator's **Merge PR** still merges it. Turning a session full-stop takes `crow:merge` off its PR and turns off GitHub auto-merge Crow armed. The watcher does the same on its next poll for any full-stop session whose PR is still labeled or armed, however it became full-stop, with the watcher on or off, and retries a failed disarm up to 3 times. On pushback, the agent runs `crow mark-wip`, which turns the PR into a draft titled `WIP: …`, once.
- **Full-send**: when the PR leaves draft, crowd adds `crow:merge` (once per ready phase: a label a person removes stays off until the PR is a draft again). The watcher merges it only when the merge gate passes, even in a repo that allows GitHub auto-merge, where it would otherwise arm `--auto` and leave the gates to GitHub. It merges the head the gate checked, pinned with `--match-head-commit` as **Merge PR** merges, and never arms GitHub auto-merge: a push after the check makes GitHub refuse, nothing merges, and the next poll checks the gate on the new head. An approval counts only if it was given on the head, so the PR waits for a fresh one after a push that GitHub doesn't carry the approval across, unless its repo merges without review. A clean update, Crow's own branch update included, usually keeps the approval; a conflict rebase or a new commit doesn't, and Crow then asks the approvers again ([When an approval goes stale](#when-an-approval-goes-stale-crow1973)). Until then the chip shows `merge-gate-hold` and what it waits on, and, when only a missing review holds a green PR, the command that opts the repo in to merging without one. An approving latest review counts even when GitHub's review decision is empty, as it is in a repo that requires no review, but not while a review request is pending.

Which mode is in force: a mode set on the session (`crow set-autonomy`, `crow new-session --autonomy`, or **Merge mode** in the session menu) wins. A session with a ticket and no mode of its own keeps the label rule above. A ticketless session is full-stop, unless its own workspace (the folder its worktree sits in) lists the repo in `fullSendRepos` (`crow workspace edit --workspace <name> --full-send-repo owner/repo`); another workspace's list doesn't count. Managers and review sessions never have one. `/crow-cascade-epic` sets each session's mode at kickoff: full-stop for its human gate, full-send for its auto gate.

crowd tells the session's agent its mode's contract, the seed: what full-stop means and when to run `crow mark-wip`, or that crowd labels and merges a full-send PR. It goes the way auto-respond's prompts go, typed into the agent's terminal or queued for an SDK session, and waits while the agent can't take one (exited, at its usage limit, still launching). crowd sends it when the mode first applies and again whenever it changes, however that came about: a ticketless session's default, `crow set-autonomy`, `crow new-session --autonomy`, or the session menu. `set-autonomy` sends it at once; otherwise the next poll does. The mode last sent is stored on the session (`autonomySeeded`), so each mode's contract goes once, across restarts too. Nobody has to pass the `seed` field of a reply on.

The mode is the operator's. Both seeds tell the agent not to change it, and `crow set-autonomy` run inside a session sets that session's own mode only to `stop`. That guard trusts the `$CROW_SESSION_ID` the CLI sends, so it stops an agent following an instruction, not one set on getting round it: full-stop is enforced against the label and the watcher, and voluntary against the session's own agent.

### Child sessions

Crow's automation follows one PR per session: the PR link is what the status responder, the auto-merge watcher, merge modes, the review rounds and completion all read. A second PR opened from the same session has no link, so nothing babysits it. `crow spawn-child` (crow#1823, behind the `threads.children` [trial flag](trial-flags.md): `crow flag on threads.children`) hands that PR to a **child session** of its own instead. The agent in a session runs it, or the operator does; MCP callers use `spawn_child` (`sessions:spawn`).

- **New work**: `crow spawn-child --repo <repo> --task "<what to do>"` makes a worktree on `feature/<slug>` off the repo's default branch and starts an agent with the task as its first message. When it opens its PR, Crow links the PR to it by its branch, as for any ticketless session. With no ticket to say why the PR exists, the first message tells the child to write the PR body itself, not with `gh pr create --fill`: the task (quoted, or summarized if it is long) and how it verified the change ([ADR 0039](adr/0039-a-thread-needs-no-ticket.md) rule 5). Review can send the PR back for lacking either.
- **An open PR**: `crow spawn-child --pr <url>` checks out the PR's branch and gives the child the PR as its `pr` link from the start, stored as GitHub gives the PR's URL, whatever case the URL was typed in. If the parent has the branch checked out in one of its other worktrees, the child takes that worktree over (its row moves to the child; the files stay where they are), and the answer's `warning` tells the parent to stop editing, committing or pushing there. A fork's PR, a closed PR, a PR another live session holds and a branch checked out anywhere else are refused.

A child's name (`--name`, or one made from the task or the PR) can't be another session's: its prompt file, `.claude/prompts/crow-prompt-<name>.md`, would overwrite that session's. A taken `--name` is refused; a made-up name steps to the next free suffix for a task, and is refused for a PR (pass `--name`). A refusal means nothing was created. That holds even when the worktree's `.claude/settings.local.json` can't be written after the session row exists: the child's commits would lack its session trailer, so Crow takes the session, its PR link and any taken-over worktree back, and the error names the file to fix before spawning again.

The child is a work session with no ticket, so its PR gets the same babysitting as any session's: auto-respond to changes-requested reviews and failing CI ([#214](#214--auto-respond-to-pr-status-changes)), the auto-merge watcher and the [merge gate](#the-merge-gate), and completion when its PR merges or closes (#1815, see [Lifecycle](#lifecycle)). As a ticketless session it is full-stop under [merge modes](#merge-modes) unless its workspace lists the repo in `fullSendRepos`.

The child runs Claude Code on the [SDK runtime](agent-runtime.md), so the SDK runtime must be on for work sessions (`crow agents set --sdk-runtime true --work-runtime sdk`). It takes the parent's model and effort when the parent runs Claude Code, and the work sessions' permission mode, except that it never starts in auto unless its parent is in auto (it starts in plan instead). It records its parent (`parent_session_id` in `crow list-sessions`). A parent may have 5 live children (`crow defaults set --max-live-children N`, 1 to 50); a sixth is refused with the list of live ones. Both first messages end with the same rule: one session, one PR, and `crow spawn-child` for the next one.

**The parent shows its children, and waits for them** (crow#1830, same flag). A child is any session whose `parent_session_id` names the parent: one from `crow spawn-child`, or one the parent's agent started while `threads.lineage` was on. The primary Manager is no one's parent here, as it is no group's. With the flag on:

- **Chips.** The parent's sidebar row and its session header show one chip per child after the parent's own PR badge, oldest first. A child with a PR gets a chip colored and glyphed like that child's own badge (checks, review, merged), with a dashed border; one with no PR yet gets a plain chip with its status pill. The tooltip names the child, and a click opens it. Past four children, the rest fold into **+N**, which lists them. `crow list-sessions` carries the same data as `children` on the parent's row.
- **Waiting on N.** An SDK parent whose own run has ended while a child is live (not completed or archived) shows a **Waiting on N** pill in place of Completed or an idle row, and its tooltip lists the live children and their states. Its own approval, question, run or red state still shows first. Its unseen completion shows once its last child finishes. An In review or Paused SDK parent, which shows no other SDK pill, shows Waiting on N on the same terms and keeps its status dot. With the `threads.inbox` flag on, a waiting parent in Active or In Review sits in the [Working section](#working-shelf-and-inbox-order-trial); a Paused one stays under Paused. With `threads.groups` on, its children sit in its group, so a folded group heading shows the most urgent of them: a child's approval, question or run outranks the parent's Waiting on N there. A child that is itself waiting on children of its own reads **Waiting on children** on its parent's chip.
- **Completion waits.** Auto-complete doesn't complete a parent with a live child when its own PR merges or closes, or when its ticket closes; crowd logs the hold once. A review session's verdict and a job's finished run still complete it as before. On the first poll after its last child completes or is archived, it completes, if its own evidence still holds. A GitHub ticket stays in the board's closed-issue search for about a day, so crowd remembers the closed ticket a hold was decided on: the parent completes on the first poll after the hold ends, however its last child goes (completed, archived or deleted), or if the flag is turned off. For a ticket-only parent whose ticket isn't in that search (a hold that began before crowd restarted), crowd reads the ticket's state directly (`gh issue view --json state`) while it has children, running or finished, so one set back to active after its children finished completes again, as a PR-linked session does. An open ticket that isn't assigned to you is read again every 10 minutes at most. Completing it by hand still works: `crow set-status --session <id> completed` answers with `live_children`, the number still running, and leaves them running.

With the flag off, rows, headers and completion are as they were.

### Child notices

A parent hears from its children without anyone relaying it (crow#1831, same trial flag). crowd sends a **child notice** to the parent when a child's run ends with no request open, when its run fails, when its PR merges or closes (as the board poll completes it), and when it waits on a question or an approval for the operator. A child's CI failures and review comments still go to the child alone, through [auto-respond](#214--auto-respond-to-pr-status-changes).

```text
[crow] Child `api-retry-backoff` (<id>): PR #12 merged. `crow get-session --session <id>`
[crow] Child `infra-terraform` (<id>): run ended, then PR #3 merged. `crow get-session --session <id>`
[crow] Child `db-migration` (<id>): waits on an approval from the operator (Bash). `crow get-session --session <id>`
```

- **Coalesced.** At most one notice waits per parent, one line per child with news since its last line. A child's events before the parent takes the notice merge into its line, in the order they last happened, so the line ends with its latest state. One child adds at most one line per 10 minutes (`crow defaults set --child-notice-minutes N`, 1 to 1440); later news from it waits for the next notice after that.
- **Delivered like your own message, in queue mode**, through the parent's input route (origin `child_notice`). An SDK parent whose turn runs gets it once the turn ends; one with an open approval or question gets it once that is answered, including a question its runner went away on, which your next message answers; one at its usage limit waits. A parent whose runner is stopped or parked is resumed by id first, on the same conversation, as your own message would. A terminal parent gets it typed into its managed terminal, as auto-respond's prompts are: once its agent is running (not at a shell) with no permission prompt open. Crow can't tell a terminal agent's turn from its prompt, so that doesn't wait for a turn to end.
- **A Stop sticks.** After you press **Stop** or **Force stop** on a parent (or run `crow interrupt`), its notice waits until the next message from you, another session or MCP reaches it, so a notice never starts the turn you just stopped, nor a runner a Force stop left down. News that comes in meanwhile joins the waiting notice.
- **Held in memory.** crowd keeps the waiting news and both holds above (a Stop, and a question its runner went away on) in memory only. A crowd restart forgets news that hadn't gone yet and ends both holds, so news that comes in after the restart can start the next turn of a parent you stopped, or of one whose question you haven't answered yet.
- **Always current.** A child with several questions or approvals open has them all on its line (`waits on 2 approvals from the operator (Bash, Edit)`). One that is answered (or expires) before the parent takes the notice leaves it, and the line says the child waits for as long as any of them is open. A run that ended or failed leaves the line once the child starts another turn, so a line never says the run ended while the child works. Both are checked again as the notice goes, against the child's event store and its runner. A question whose runner went away, which you answer with an ordinary message, isn't news, since Crow can't tell when it is answered: the cut run's "run failed" says the child stopped, and its later runs are news as usual. A child with nothing else to say has no line, and a notice with no lines isn't sent.
- **Only to a parent that can use it.** An archived or deleted parent gets nothing: the news is dropped, and crowd logs that. A completed parent's conversation is resumed for it. With the trial off nothing is sent, and news waiting when it is turned off is dropped.
- **Only from children `spawn-child` started with notices on.** `crow spawn-child --no-notify` (`notify: false` on the RPC and on MCP `spawn_child`) turns them off for one child. A session that only records a parent (`threads.lineage`) sends none.

crowd logs one line per notice: `[ChildNotice] parent=<id> children=<ids> events=<kinds>`, the kinds among `run_ended`, `run_failed`, `pr_merged`, `pr_closed`, `question` and `approval`.

**Stopping and archiving with the parent.** These reach the parent's live children `spawn-child` started (with notices on or off), never a session that only records the parent (`threads.lineage`: one `start-work`, `start-review`, `new-session` or `create-manager` made from it), nor a child spawned before child notices existed. With the trial on, pressing **Stop** on a parent in the web stops it at once and, when some of those children run their turn on the SDK runtime, asks "Also stop its N children?": **Stop all** stops their turns too (and leaves alone a turn the parent started since its Stop), **Only this one** (or Esc) leaves them running. `crow interrupt --session <uuid> --with-children` does the same from the CLI. Archiving a parent with live children archives it alone, and `crow set-status`'s answer asks about them in a `warning`; `crow set-status --session <uuid> archived --with-children` archives them too. Archiving a child never touches its parent.

### Second PRs

An agent told "one session, one PR" can still open a second PR by hand, or have one open on a branch it checked out. With the `threads.children` flag on, Crow catches it and asks (crow#1833). Nothing new is fetched: the PR-link pass already reads your open PRs on every board poll, and a second PR of a live work session is an open PR that:

- is not the session's own `pr` link, and no live session holds it as its `pr` link;
- is not from a fork;
- is tied to the session by at least one of: a primary `custom` link to it (the old workaround), its head branch checked out in one of the session's non-primary worktrees, or a `crow add-link --type pr` with its URL that Crow skipped because the session already has a PR.

A link Crow captured from the agent's output alone doesn't count, and neither does the branch of the session's primary worktree (that is its own PR's).

Crow doesn't adopt it. The web Inbox gets a **Second PR** card per PR, "PR #N in owner/repo isn't watched. Give it its own session?", with what tied it to the session and two buttons. **Spawn a child** runs [`crow spawn-child --pr`](cli-reference.md#crow-spawn-child) with the session as parent: the child checks the PR's branch out (taking over the parent's worktree when the branch is there) and owns the PR from then on, so the card goes. The parent's agent didn't run that spawn and never reads its answer, so on a takeover crowd tells it itself: one line to stop editing, committing or pushing in that worktree. A running terminal agent gets it at once. An SDK agent gets it as a queued message: at once if it can take one, otherwise once it can (its runner back, its pending request answered, its usage limit over). An agent that isn't running, or a usage-limited terminal agent, isn't told. The dialog shows the answer's `warning` (the takeover, a child whose agent didn't start and how to start it) and which of the three it was: told, told once it can take a message, or not told, so tell it yourself. `crow spawn-child --parent <session> --pr <url>` run from a Manager or your own terminal does the same: the CLI asks crowd to tell the parent's agent, and the answer's `parent_notice` says which.

A second PR whose branch is checked out in the session's **primary** worktree (the agent switched branches there to open it) can't go to a child yet: a child can't take the worktree its parent's agent works in. **Spawn a child** is refused with what to do: switch that worktree back to the session's own branch, then spawn again, and the child gets a worktree of its own on the PR's branch. The `add-link` hint tells the agent the same. **Not separate work** records a dismissal on the session: that PR is never offered to it again. The same offers are `pr_offers` on `crow list-sessions` and `crow get-session` rows, and [`crow pr-offer list`](cli-reference.md#crow-pr-offer-list--crow-pr-offer-dismiss) / `crow pr-offer dismiss` are the CLI's view and its Not separate work. crowd.log has one `pr-offer:` line per new offer and per dismissal.

With the trial on, `crow add-link --type pr` with a second URL still skips it, as it always has, but now says why: `"reason": "session_has_pr"` and a `hint` naming `crow spawn-child --pr <url>`. Running it again with the session's own PR URL is the same quiet skip as before. The skills' contract says the same: one PR per session; another PR goes to a child with `spawn-child --pr`, never in as a `custom` link; and if `spawn-child` can't take it (the trial is off, or it is a GitLab merge request, since `spawn-child` takes only GitHub PRs), the agent links it as `custom` and says so in its summary. A GitLab merge request's skip says that in its `hint`, and isn't recorded for an offer.

`crow automation set --children-auto-adopt true` (off by default) skips the question: each new offer is handed to `spawn-child --pr` as soon as it is found, once per session and PR in each run of crowd, one spawn at a time across polls. Which offers it tried is kept in memory only: after crowd restarts, an offer still open (a refused one, or one whose child was archived with its PR still open) is tried again. Only a session that already holds a PR of its own has its offers adopted: a PR opened before then may be the session's first, waiting on its agent's `add-link --type pr`, so it stays a card. Before each spawn it reads both settings again and checks the PR is still offered, so an offer you dismiss while an earlier spawn runs isn't adopted. Only a spawn counts as a try: an offer passed over without one (a setting switched off before its turn, the session's own PR gone) is handed over again on a later poll once it qualifies. A PR whose branch is checked out in the parent's primary worktree waits, logged once, and is tried again on each poll until the parent has switched back. It tells the parent's agent about a takeover as **Spawn a child** does. A refusal that can pass on its own (a failed `gh` read of the PR, a failed `git` step, a path another spawn holds) is logged and tried again on the next polls, up to three more times. Any other refusal (the SDK runtime off for work sessions, a parent at its live-children limit), or one still failing after those tries, is logged and the card stays, so you can answer it. A child whose agent didn't start, and a takeover the parent's agent couldn't be told about, get their own `pr-offer:` lines in `crowd-automation.log`, with the warning. With the trial off nothing is offered and nothing is adopted; turning it off drops the open cards, and the dismissals are kept.

### New sessions from the sidebar (trial)

The web sidebar's **+** can start a coding session straight away, with no ticket and no Manager turn (crow#1834). It runs as the `threads.quickSpawn` [trial flag](trial-flags.md), off by default: `crow flag on threads.quickSpawn` starts a week's trial, and the sidebar follows within one poll. With the flag off, **+** makes a Manager as before.

- **The draft.** With the flag on, a plain click on **+** opens a new-session draft in the main pane (`#/new-session`): a workspace (the last one you started in, else `defaults.managerWorkspace`), a repo cloned in that workspace (the last one you started in there is preselected; [`crow workspace repos`](cli-reference.md#crow-workspace-repos) lists them), and a prompt. A picked repo stays picked: a failed listing leaves it as it is, and while listings no longer have it (moved, renamed, or its folder unreadable) the picker asks, however often you reopen the draft, until you pick one; if it comes back, it's selected again. A picked workspace that is removed or renamed is treated the same way. If the workspaces or a workspace's repos can't be loaded (crowd is restarting, say), the draft says so and tries again once the page is connected to crowd again, and on its 20-second poll; **Try again** does it at once. It looks again the same way while there is no workspace or no repo to offer, so one added from Settings → Workspaces, or a repo cloned since, shows up (**Look again** checks the repos at once). ⌥-click, right-click and a long press on **+** still open the New Manager dialog, and the draft has a **Start a Manager instead** link. The flag's state is kept with the sidebar's cache, so after a reload **+** opens the draft before crowd's first answer; with no cache yet, **+** asks crowd first rather than make a Manager on a guess.
- **Enter** (or **Start**) starts the session and opens it once its agent has the prompt. **⌘/Ctrl+Enter** (or **Start & next**, or ⌘/Ctrl-click on Start) starts it in the background and opens a fresh draft with the same workspace and repo. In a session's own composer, ⌘/Ctrl+Enter still queues the message: the new binding is the draft's alone. On a phone's on-screen keyboard Enter is a newline, as in the session composer; tap Start.
- **What it starts.** Sending calls `spawn-child` with no parent and the prompt as its task, and nothing else: no Manager, no ticket fetched or made, nothing typed anywhere. The session is a [child session](#child-sessions) without a parent: a work session named `{repo}-{slug}` from the prompt, in its own worktree on `feature/{slug}`, running Claude Code on the SDK runtime. Its first message is the prompt as typed, then the one-PR rule. With `threads.children` on, the rule says to start a child for a second PR; with it off, a child would be refused, so the rule says to name the other change in the session's final message for you to start instead, and not to turn a trial flag on for it. It completes when its PR merges, and not before its own live children finish if it started any; one that never opens a PR stays open.
- **In the sidebar.** The session shows at once under **Starting**, until its own row arrives: a new session named as crowd names this start's, `{repo}-{slug}` from the prompt (or with a `-2`, `-3` suffix). So two starts in one repo each keep their own row until their own session arrives.
- **When crowd refuses it** (the repo isn't cloned, the path is refused, the SDK runtime is off for work sessions, the trial is off), nothing was created: the draft keeps the text and shows crowd's message. A background start that is refused after you typed something new, or picked another workspace or repo, shows a **Couldn't start** row instead; click it to put the prompt back in the draft. A row stays until the draft holds that very start (its prompt, in its workspace and repo), you dismiss it, or the page reloads, so one prompt refused in several repos keeps a row for each.
- **When the answer is lost** (the page lost its connection to crowd, even because some other message was too large for it, or gave up waiting), the start may well have gone through: crowd finishes a spawn it began. So it isn't shown as refused. Its row stays under Starting, marked **Lost touch**, until its own session arrives or crowd answers late, and from Enter the prompt leaves the draft, so Enter can't start it twice. Its own session is told by its name, `{repo}-{slug}` (the slug from the prompt's first four significant words, as crowd makes it). So while another start from the page shares that name and is still open, no session settles the lost one: it keeps its row, and its prompt, until the other is answered, and a lost start that made no session keeps them until you dismiss it. A session of that name started elsewhere (another tab, `crow spawn-child`, MCP) can't be told apart from its own, and does settle it. Click the row to put the prompt back; it asks first, since sending it again could make a second session.
- **A reload clears the draft.** Its text and its Starting, Lost touch and Couldn't start rows live in the page, as Chat's drafts do; only the last workspace and repo used are kept. A start crowd already has still runs, and its session shows up in the sidebar like any other. A refusal that comes after the reload isn't shown, and its prompt is gone: crowd logs it in `~/Library/Logs/crow/crowd-automation.log` as `spawn-child: refused (<code>): …`.

A `spawn-child` with no parent passes on `threads.quickSpawn` as well as on `threads.children`, so the draft needs only its own flag. A spawn under a parent still needs `threads.children`, so without it the sessions the draft starts can't start children of their own (see **What it starts**). Spawns in one clone fetch origin one at a time, since two overlapping `git fetch` runs fail when origin has moved; a fetch that meets a ref lock held by a git outside crowd is tried once more. Each fetch has 90 seconds, in every `spawn-child` (children, MCP and dispatch too): one stuck on a dead connection is stopped then, its spawn is refused saying so, and the next spawn in that clone goes ahead. A healthy fetch that needs longer, in a clone far behind origin, is stopped too, and a killed fetch keeps nothing, so the refusal names the `git fetch` to run in that clone yourself before you try again.

## Folding sidebar sections

Click a section's heading in the web sidebar (Jobs, Active, Reviews, In Review, Paused or Completed) to fold it to the heading and its count. Each section starts open, and each browser remembers the ones you fold. A folded heading shows the most urgent status inside it: an approval or a plan, then a question, then an exited agent, a usage limit, a failed run, Working, a parent waiting on its children, and an unread finish. So a session that needs you still shows, whatever open section it is in. As on their open rows, sessions in In Review and Paused don't count as Working or unread. A folded Completed shows only a review that failed, or one that Crow stopped prompting about. The session you have open is hidden with the rest of its section. The sections the trials below add (Working, Settled, Snoozed) fold too.

## Working shelf and inbox order (trial)

The web sidebar can keep running sessions out of the way and bring each one back when it needs you (crow#1819). It runs as the `threads.inbox` [trial flag](trial-flags.md), off by default: `crow flag on threads.inbox` starts a week's trial, and the sidebar follows within one poll, with no reload. With the flag off, there is no Working section and nothing here applies.

- **The Working section.** A work session or review whose agent is running a turn, or whose subagents are still running after its turn ended, and that waits on nothing, leaves **Active**, **In Review** or **Reviews** for **Working**, just below Active. Click its heading to fold it to the heading and its count. Each browser remembers whether it is folded. A session with a pending approval or question is never under Working, and neither is one whose agent exited or hit its usage limit. Jobs keep their section, and extra Managers keep their place and drag order.
- **Back to the top.** When the turn ends, fails or asks you something, the session goes back to its own section, at the top. crowd already holds an SDK session at `working` for 2 s after a run ends, so a queued next run doesn't bounce the row. A terminal session gets the same 2 s grace in the browser. Neither is held when it now needs you. An SDK session whose turn ended with only background commands or Monitors still running (a dev server, say) is at its prompt, with its reply there to read, so it comes back too. One with a background subagent or workflow running stays under Working until the last one ends and the agent has read it.
- **The order.** Active, Working, In Review and Reviews sort by `inbox_at`, newest first: the latest of the session's creation, the last prompt it was sent, the end of its latest run and the opening of the request it waits on ([`crow list-sessions`](cli-reference.md#crow-list-sessions)). Paused and Completed keep their order.
- **The pills.** Active rows say what they need:

  | Pill | Means |
  |---|---|
  | **Needs you** | An approval or a question waits. The tooltip says which. |
  | **Plan ready** | The agent's plan waits for your approval (an `ExitPlanMode` request, SDK sessions). |
  | **Failed** | The last run failed. |
  | **Unread** | The latest run finished since you last opened the session (SDK sessions). It was **Completed** before. |
  | **Working** | A turn is running, with its time so far, or its subagents still are. The pill and the section use one test, so a row in Active never says it. A session in review that is working sits in the section with no pill. |

  Terminal rows get **Needs you** from a permission prompt or question, and **Working** from their hooks, timed from the last prompt. Their other states (Done, Waiting, Agent exited, the usage limit) look as they did.

The trial's metric is how fast you answer a "needs you" request: the average minutes from an SDK approval or question opening to its answer, before and during the trial. Its keep-or-kill verdict follows the week.

## Settling sessions (trial)

A session you are done with for now, but don't want to end, can be **settled** (crow#1827). It runs as the `threads.settle` [trial flag](trial-flags.md), off by default: `crow flag on threads.settle` starts a week's trial, and the sidebar follows within one poll. With the flag off, completion, cleanup and the sidebar behave as before, and `crow settle-session` is refused.

- **Settling by hand.** Hover a row and click its tray button, pick **Settle (done for now)** in the session menu, or run `crow settle-session --session <uuid>`. The row leaves **Active**, **In Review** or **Reviews** for **Settled**, a section just above Completed that stays folded to its heading and count until you open it (each browser remembers). A toast offers **Undo** for 5 seconds. Work sessions, reviews and extra Managers can be settled. The primary Manager and job runs never are, and neither is a session waiting on an approval or question: answer it first.
- **Its runner is parked.** A settled SDK session's runner is parked at the next reaper pass (every 30 s) once nothing holds it, with no idle wait and even with its SDK view open. The holds are [crow#1818's](agent-runtime.md): a running turn, an open request, a Stop in progress, live background work, an armed wakeup or cron, a queued message, or an auto-respond prompt on its way. Its next message starts a new runner on the same conversation, as for any parked session.
- **Coming back.** Any new turn brings it back: your message, MCP `send_prompt`, a Crow prompt such as a failed check, or a wakeup the agent armed. So does a new approval or question, or `crow unsettle-session` (**Unsettle** in the menu). It returns to its own section, and `unsettled_at` records when.
- **Auto-settle.** In the tracker's pass, beside auto-complete and cleanup, an active, paused or in-review session settles itself once it has been idle for 7 days, counted from the latest of its creation, its last prompt, its latest run's end and its last unsettle. It never settles while an approval or question is open, a turn or background task runs, Crow holds a prompt or a message is queued for it, or it has a PR link whose PR is open (or not yet known to be closed): such a session waits for its PR, which completes it. Nor does it settle the primary Manager, a job run, or a session with auto-settle off: `crow set-auto-settle --session <uuid> off`, or **Never auto-settle** in the menu. A terminal session's last prompt is held in memory, so after a crowd restart its 7 days count from its last turn's end.

**Settled is not completed or archived.** It is an attention state beside the session's status (`settled_at`, `unsettled_at` and `auto_settle` on [`crow list-sessions`](cli-reference.md#crow-list-sessions) and `get-session`). The session stays active, paused or in review, keeps its worktree, branch, terminals and links, and its ticket and PR automations run as before. Auto-complete still completes it when its ticket closes or its PR merges, and then it is under Completed like any other. Retention cleanup reads only completed and archived sessions, so a session is never deleted for being settled, however long ago. Archiving a settled session is like any archive.

The trial's metric is how many rows the open sections hold: the open, unsettled sessions in Active, In Review and Reviews, before and during the trial.

## Session groups (trial)

The web sidebar can group sessions under collapsible headings, by parent, by epic or by hand (crow#1826). It runs as the `threads.groups` [trial flag](trial-flags.md), off by default: `crow flag on threads.groups` starts a week's trial, and the sidebar follows within one poll. With it off, the sidebar is as it was; the groups and their members are kept for when it is on again.

- **Headings inside sections.** The status sections stay. Inside each one, every group with members there draws as a heading above the section's ungrouped rows, with its members indented under it, in the order of the section's rows (so newest first while `threads.inbox` is on). A group with members in two sections has a heading in each.
- **Folding.** Click a heading to fold it. A folded heading shows its member count and its most urgent member's status, in the SDK pill's order: an approval or a plan, then a question, then Working, then an exited agent, a usage limit, a failed run and an unread finish. The session you have open stays visible under a folded heading. Each browser remembers which headings are folded, per section, and a new heading starts open.
- **How sessions join.** With the flag on, crowd places each session once, the first time it qualifies. A session with a recorded parent (`parent_session_id`, from the `threads.lineage` flag) joins its parent's group, made and named after the parent if needed; a work parent joins it too, and a Manager parent keeps its place among the Managers. The primary Manager doesn't count as a parent: most work starts there, and one group of everything it spawned would be the flat list again. A session with no group whose ticket has an epic joins that epic's group, made and named after the epic if needed, so a cascade's coders group under their epic even when no parent was recorded. An epic group made before the epic's title loaded is named after its key, and takes the title once a session brings it, unless you renamed the group. A session you move out of a group stays out.
- **By hand.** A row's menu has **Add to group…**, **Move to group…** and **Remove from group**. In selection mode, **Group…** adds every ticked session at once, and each heading has a select-all. A heading's **⋯** (or right-click) renames or deletes its group; deleting ungroups its sessions and keeps them out. Deleting a parent or epic group doesn't stop the rules: a later session with that parent or epic starts a new group of its own. The same changes are [`crow group`](cli-reference.md#crow-group-list--create--rename--delete--add--remove).

The groups live in `store.json` (`sessionGroups`); `list-sessions` rows carry `group_id`. The trial's metric is how many sidebar rows are on screen with groups folded, against the number of open sessions.

## Snooze (trial)

You can snooze a session until a time, so it stays out of your way until then. It wakes early only when it needs you (crow#1828). Snoozing runs as the `threads.snooze` [trial flag](trial-flags.md), off by default: `crow flag on threads.snooze` starts a week's trial. With the flag off, `crow snooze-session` and `crow unsnooze-session` refuse, naming the flag, and the sidebar is unchanged. Turning the flag off ends every snooze still running on crowd's next check.

- **Snoozing.** Pick **Snooze…** in a session's menu (right-click the row, or its ⋯), or run [`crow snooze-session`](cli-reference.md#snooze-crow-snooze-session-crow-unsnooze-session). The dialog's presets are worked out in your browser's time zone and sent to crowd in UTC: in 1 hour, in 3 hours, this evening at 18:00 (tomorrow's once it is past 18:00), tomorrow at 9:00, Monday at 9:00 (a week out on a Monday), indefinitely, or a date and time you pick. Any open session can be snoozed, extra Managers and job runs included, except the primary Manager. A session that is completed or archived while snoozed leaves its snooze, with no wake. While its agent waits on an approval, a snooze is refused, because it would block the agent out of sight. With a question open, it is allowed: the question stays open and doesn't wake it.
- **While it sleeps.** It leaves its section for **Snoozed**, just above Settled and Completed. A session that is settled and snoozed shows under Snoozed, since it says when it comes back. That section is folded to its heading and count until you open it, and each browser remembers whether it is open. Each row says when it wakes, and its tooltip says what else wakes it. An SDK session's runner parks as soon as nothing holds it ([parked sessions](agent-runtime.md)), with no 10-minute idle wait and whether or not `threads.idlePark` is on. Snoozing the session you have open takes you home, so its view lets go of the runner. The session keeps working: Crow's own prompts, such as a failing check or a change request, still reach its agent, starting a parked runner, and they don't end the snooze.
- **Waking.** crowd checks every snoozed session every 30 s, with or without a browser open. The snooze ends at its time, or earlier on the first of these that happens **after** it was snoozed:

  | Wakes it | |
  |---|---|
  | Its time comes | `timer` |
  | The agent asks for an approval | `approval` |
  | The agent asks a question | `question` |
  | A run fails | `failed_run` |
  | You send it a message (the web composer, or `crow send` from outside a Crow session) | `operator_message` |
  | With `--wake-on review` (or the dialog's box): a reviewer requests changes, or its self-review asks for changes | `review` |
  | With `--wake-on checks`: a check on its PR newly fails | `checks` |
  | With `--wake-on closed`: its PR is merged or closed | `closed` |

  A finished run never wakes it, and neither does a message from another session, an MCP client or Crow itself. A message you queue counts when you queue it, so one you queued before snoozing doesn't wake it when the queue sends it. A terminal session wakes for a permission prompt or question newer than the snooze. Its agent's other notices, such as Grok's at its prompt or OpenCode's state bridge going down, neither wake it nor refuse a snooze. A check that was already failing when you snoozed, or a PR already closed, wakes nothing.
- **After it wakes.** It goes back to its own section with a **Woke** pill, which stays until you open the session. Waking doesn't start a parked runner. `get-session`, `list-sessions` and MCP `list_sessions` carry `snoozed_until`, `snoozed_at`, `snooze_wake_on`, `last_snooze_wake_at`, `last_snooze_wake_reason` and `snooze_woke`. **Unsnooze** in the menu, or `crow unsnooze-session`, ends a snooze as your own choice, which is not a wake: it shows no Woke pill.

Each snooze, wake and unsnooze is one `[Snooze]` line in crowd's log. A wake line names its reason, and a snooze line made within 10 minutes of a wake is marked as a noise wake. The trial's metrics come from those lines: snoozes a day, early wakes by reason, and noise wakes (the session snoozed again within 10 minutes of waking).

## Catch up (trial)

Crow completes a work session only on positive evidence that it is finished ([Lifecycle](#lifecycle)): its ticket closed, with its PR, if any, merged or closed; or, with no ticket, its PR merged or closed. A session whose problem someone else fixed on main, or whose work a teammate's PR overtook, sees none of that, so it stays in the sidebar until you read it end to end. So does one whose PR merged or closed while its ticket stays open, which Crow keeps open on purpose: the ticket may have work left. The bundled `crow-catch-up` skill does that reading (crow#1829). It is installed in every dev root, works by name in any session, and is ported from tstack's `catch-up` skill.

- **What it checks.** Against freshly fetched `origin` and live GitHub: whether the session's PR merged or closed, whether the problem is still on its base (it cites the commit that removed it), whether a teammate's merged PR or further-along open PR covers it (it cites the PR), and whether its ticket was closed. It proposes **DROP** only on clear evidence. A borderline call is **CONTINUE**. While the ticket is open, a merged or closed PR is not enough for a DROP: the skill checks the ticket against what landed, and anything left, or unclear, is CONTINUE. `--stale`, which reads states and not code, proposes CONTINUE for every session whose ticket is open, unless a teammate's open PR on that ticket is further along.
- **DROP asks first.** It lists the exact actions and asks once. Close the session's own PR, only if you (the `gh` viewer) authored it. Close its ticket, only if you opened it, only on evidence that the ticket's own work is done or no longer wanted (never because the session's PR merged or closed), and not when a teammate's open PR will close it. Comment on that teammate's open PR, ending with the Crow footer. Then `crow settle-session`, last, and only if every earlier step succeeded. Nothing is written before your yes, and it never merges anything. Settle needs the `threads.settle` trial ([Settling sessions](#settling-sessions-trial)); a session Crow already completed because its ticket and PR closed needs no settle.
- **CONTINUE summarizes.** Under 100 words: what this is, where it's at, what's left, and the next step. When the branch is behind its base it says by how many commits and names `/crow-modernize`. It doesn't rebase or push.
- **From a Manager.** `/crow-catch-up --session <uuid>` reads another session through `crow get-session`, `crow list-links`, `crow list-worktrees`, `git -C` and `gh`, and sends nothing into it, so a large idle session isn't made to re-read its context and a stopped runner isn't started. `/crow-catch-up --stale [days]` (default 3) lists every active or paused work session whose last model call (`context.last_request_at`) is that old, one line each with a proposed verdict and an evidence link, and marks the ones already settled or snoozed. It writes nothing.

**In the web UI** Catch up runs as the `skills.catchUp` [trial flag](trial-flags.md), off by default: `crow flag on skills.catchUp` starts a week's trial, and the sidebar follows within one poll. With it on, an open work session's menu has **Catch up…**, and an active or paused work row idle 3 days or more draws a **Catch up** button in its badge line, unless the sidebar shows it as settled or snoozed: you, or a catch-up's own DROP, already set it aside, and its menu still has the item. Each press is a fresh check. It opens the New Manager dialog with the session's own workspace preselected (the folder its worktree sits in), and starts a Manager named `catch up <session>` (with ` (2)` and so on when that name is taken), seeded with `/crow-catch-up --session <uuid>` and the path of the installed `SKILL.md` for harnesses that don't run `.claude/skills/`. The web then links that Manager to the session's id (a custom `crow://session/<uuid>` link, which the header doesn't draw), so a session's earlier catch-ups are found by its id, never by name. While one is open, the menu also has **Open earlier catch-up**, and the dialog says that a fresh check starts from now. Nothing is sent into the idle session. With the flag off, the menu and rows are as they were.

During the trial a DROP only proposes, whatever the flag says. Whether it may act without asking is decided at the verdict, in a separate change. The trial's metric is the share of catch-ups that propose DROP, and wrong drops: a proposed DROP you decline or later reverse (target 0). The skill's report starts with `DROP:` or `CONTINUE:`, and a declined DROP ends with `DROP declined: nothing changed.`, so both can be counted from session logs.

## Automation notifications

Every automation above acts without you asking, so each one announces itself. Alongside the
five agent/PR events (Task Complete, Agent Waiting, Review Requested, Changes Requested, CI
Failing), the daemon pushes seven **automation** events to connected clients at the moment a
watcher acts:

| Event                    | Fires when                                                              |
| ------------------------ | ----------------------------------------------------------------------- |
| Auto-Workspace Created   | A `crow:auto`-labeled assigned issue triggered `/crow-workspace`, or, with [deterministic dispatch](#deterministic-dispatch-experimental) on, any dispatch created its session (named in the title) or failed (`Workspace setup failed`, naming the fallback Manager when one opened) |
| Auto-Merge Enabled       | Crow enabled auto-merge on a `crow:merge`-labeled PR                     |
| Auto-Merge Blocked       | Crow gave up on a `crow:merge` PR (needs attention — a permanent skip latches, so nothing re-announces it) |
| Branch Rebased           | An auto-rebase (or merge) succeeded and pushed                              |
| Rebase Conflicts         | An auto-rebase hit conflicts (needs attention — deliberately harsher tone) |
| Rebase Stuck             | An auto-rebase can't proceed — a dirty worktree (Crow's own `.claude/settings.local.json` edits don't count, CROW-1785), or local commits a force-push would destroy (needs attention; fires once per PR + reason) |
| CI Queue Needs You       | The experimental [CI queue controller](ci-queue-controller.md) needs a decision: a holder lost `ci:full`, a failure got no fix, a session PR has no `crow:merge`, a green PR won't merge, or it stripped a PR you may have labeled by hand. Carries buttons |
| Config Reloaded          | `{devRoot}/.claude/config.json` changed and was picked up               |

Each has its own **Enabled / Play sound / System notification / Sound** row under
**Settings → Notifications**, on top of the global mute and sound/system category toggles.
Unlike the session events, these are not suppressed when you are already looking at the
session they belong to — an action Crow took on your behalf is worth surfacing either way.

Transport is the existing `/rpc` WebSocket: the daemon broadcasts an idless JSON-RPC
`notify` frame (`EventHub.notifyFrame`), which the web client turns into a chime plus a
browser/Tauri notification with the same 2s per-`(key, event)` dedup as everything else.

A frame may carry `actions` (crow#1787): buttons, each either an RPC call (`{label, method,
params, cli}`) or a link (`{label, url}`). The notification center (the bell) shows them on the
entry, and a click answers it once. The client calls only the RPCs it allows
(`ci-queue-control`, `add-merge-label`), whatever a frame says, and opens only http(s) links.
The CI queue controller's decisions use them; every other event's frame is unchanged.

## Per-PR feature notes

Short descriptions of each shipped automation, in roughly the order they fire during the lifecycle.

### #211 — Auto-create workspace on `crow:auto` / `crow:explore` label

When an issue assigned to you carries the `crow:auto` label *and* the **Auto-launch workspaces** toggle is on (PR #312, off by default), the issue tracker auto-creates a workspace for it on the next polling cycle (every 60s). It picks the right repo, opens a worktree, captures ticket metadata, and launches Claude Code in plan mode with the issue context. A `crow:explore` label on the same watcher bootstraps an exploration session instead (CROW-1149): same worktree/session, read/explain seed prompt, no In Progress board move and no PR. If both labels are present, `crow:auto` wins and both are stripped. Issues in `excludeTicketRepos` are skipped. While the toggle is off the labels are left in place, so flipping it on later still picks up previously-labeled issues.

**Which Manager runs it (CROW-1501).** The `/crow-workspace` line goes to the primary Manager, unless the primary's context is `large` and its prompt cache has expired (the `context` fields of `crow get-session`, see [Context size and compaction](context-compaction.md)). Then the dispatch would rebuild the primary's whole cache, and it needs none of that history, so Crow sends it to an extra Manager named `auto-dispatch` instead:

- Each issue is tagged with a workspace in the usual extra-Manager order: the workspace that claims the issue's repo, else `defaults.managerWorkspace`. If neither exists, that issue goes to the primary as before. An `auto-dispatch` Manager only ever takes issues of its own workspace, because a tagged Manager uses that workspace's gateway and log sync.
- An existing `auto-dispatch` Manager in that workspace (the newest one, if there are several) is reused while it is idle or working and not itself cold and large.
- Otherwise Crow starts a new one (`auto-dispatch`, `auto-dispatch 2`, …) whose first prompt tells it to run the `/crow-workspace` line. Issues of one workspace labeled in the same polling cycle share one new Manager (`/crow-batch-workspace`).

A primary whose context size or cache state is unknown (no transcript yet, or a harness without one) always gets the dispatch. Each reroute writes a `crow:auto:` line to `crowd-automation.log`, and the Auto-Workspace Created notification names the Manager. The size threshold is `contextCompaction.minContextTokens`. Raising it to the maximum (10,000,000) effectively keeps every dispatch on the primary. Finished `auto-dispatch` Managers can be deleted like any extra Manager.

### #189 — Manager auto permission mode

The Manager terminal launches in `--permission-mode auto` by default so orchestration commands run without per-call prompts. On Claude Code 2.1.257–2.1.338 a one-time extra-workdir Read prompt could stall the pane (CROW-1176); 2.1.339 removed it (#1673). `--permission-prompts none` does not apply to that TUI (CROW-1215). Toggle is at **Settings → Automation → Manager Terminal**. See above for plan / model requirements.

### #182 — Positive-evidence auto-complete

Auto-complete (PR merged / issue closed) no longer fires solely because the ticket dropped out of the open-issue list. Work sessions need a MERGED/CLOSED PR record in the payload, or the ticket URL in the recently-closed set. A Claude Code terminal is **not** required (`decideSessionCompletions` does not look at one). The ticket may be `session.ticketURL` (`set-ticket`) or a `.ticket` add-link row (CROW-1244) — the two stores are the same product concept. A work or job session with no ticket completes on its `.pr` link alone, on the same MERGED/CLOSED record and only when the cycle's PR data is complete (#1815). The floor guard, which skips a cycle whose open-issue list is empty while ticketed sessions exist (a likely partial fetch), holds back only ticketed sessions, and PR-only sessions don't count toward it. Review sessions complete on a `.pr` link alone, under their own rules.

### #213 — Auto-suggest opening a PR

When a session completes its work locally but no PR is linked, Crow surfaces a "Open PR" suggestion on the session detail surface. Clicking it walks Claude Code through `gh pr create` against the session's branch.

### #209 — Auto-start review sessions for opted-in repos

A per-workspace setting (Workspaces → edit workspace → Auto-review). When on, any reviewable PR in that workspace's repos triggers a review session in the background — Crow clones into `{devRoot}/crow-reviews/`, launches Claude Code with the review prompt, and surfaces it on the review board when ready.

### #214 — Auto-respond to PR status changes

See the **Auto-respond** toggles in the Settings tab section above. Crow watches the PR for review-changed and check-failed transitions on the standard 60-second polling cycle.

### #299 — Auto-merge on `crow:merge` label

When a PR linked to an active Crow session carries the `crow:merge` label, the IssueTracker enables GitHub native auto-merge on the next poll. Eligibility is conjunctive: the label must be present, at least one commit on the PR must carry a `Crow-Session: <uuid>` trailer whose UUID matches a session this Crow instance knows about, and the PR must not be a draft / conflicting / changes-requested. The merge method is hard-defaulted to **squash with branch delete** to match the existing `/merge-pr` quick action.

Crow does not babysit the merge — GitHub queues it server-side and fires once required checks settle. Enablement is one-shot per PR: `Session.autoMergeEnabledAt` is persisted on success, and an in-memory dedupe set protects the gap between dispatch and persistence. Trailer-with-unknown-session is treated as not-Crow-authored (defensive: someone copy-pasting our trailer convention into a hand-written commit should not be able to trigger auto-merge). If the repo has GitHub **Allow auto-merge** disabled (`enablePullRequestAutoMerge`), Crow logs once and stops retrying for that PR for the process lifetime rather than spamming every poll (CROW-621); transient `gh` failures still retry.

#888 addressed the silence around that permanent skip. Crow now reads `Repository.autoMergeAllowed` from the GraphQL fetch it was already making, so the repo-policy case is detected *before* the failed mutation rather than by string-matching its error (the error match survives as a backstop for records where the field wasn't fetched). The twelve skip reasons — previously six enum cases plus six ad-hoc string literals — are one enum carrying a log-stable `rawValue`, a human sentence, and a permanence flag; the verdict is published to `AppState.autoMergeState` and shipped on `list-sessions-live` as `auto_merge_state` (`{phase, reason, message, permanent}`). Reasons the PR pill already renders (conflicts, changes-requested, no label) are deliberately *not* republished, so two surfaces can't disagree about one PR (CROW-773). A repo that forbids auto-merge now also gets a direct squash-merge fallback for fully green, approved, Crow-authored PRs.

Audit trail: each enable writes `[Crow] Auto-merge enabled on <pr-url> (session <uuid>, squash)` to the system log and posts a banner notification; each permanent block writes an `auto-merge:` line and fires an **Auto-Merge Blocked** notification, once per (PR, reason).

### #137 — Session analytics via OpenTelemetry

Claude Code's OpenTelemetry exporter is wired up so each session emits standard OTLP metrics for token counts, tool-call latency, and turn duration. Configuration follows Claude Code's own env vars (e.g. `CLAUDE_CODE_ENABLE_TELEMETRY`, `OTEL_EXPORTER_OTLP_ENDPOINT`); Crow does not collect telemetry itself.

## Where it lives

| Concern                          | File                                                                                              |
| -------------------------------- | ------------------------------------------------------------------------------------------------- |
| Settings tab UI                  | `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/settings.js` (shell) + `settings-*.js` (tab bodies, CROW-1160) |
| CLI verb (`crow automation`)     | `Packages/CrowCLI/Sources/CrowCLILib/Commands/AutomationCommands.swift`                                |
| `automation-*` RPC handlers      | `Packages/CrowDaemon/Sources/CrowDaemon/SettingsRPCHandlers.swift` + `Packages/CrowEngine/Sources/CrowEngine/SettingsRPCSupport.swift` (`SettingsRPC.automationJSON`, `ListPatch`) |
| Persisted toggles                | `Packages/CrowCore/Sources/CrowCore/Models/AppConfig.swift` (`ConfigDefaults`, `AutoRespondSettings`) |
| Manager auto-permission decision | `Packages/CrowEngine/Sources/CrowEngine/SessionService.swift` (Manager command rebuild)                                    |
| Auto-create / auto-respond loop  | `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift` (60s polling cycle)                                         |
| Review session auto-start        | `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift` + per-workspace flag in `AppConfig`                         |
| Auto-merge watcher (`crow:merge`)| `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift` (`applyAutoMerge`, `extractCrowSessionUUIDs`, `crowAuthored`) |
| Settle and auto-settle (crow#1827) | `Packages/CrowEngine/Sources/CrowEngine/SessionSettlement.swift` (rules, `decideAutoSettle`), `SessionService+Settle.swift`, `EngineSettleRPCHandlers.swift`, `SessionCompletionController.swift` (`autoSettleIdleSessions`); the park in `Packages/CrowDaemon/Sources/CrowDaemon/AgentRuntimeSupervisor.swift` (`Retirement.settled`) |
| Auto re-request review            | `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift` (`applyAutoReRequestReview`, `autoReReviewSkipReason`, `agentSettled`) + `AutoReReviewController.reRequestTrigger` + `PRStatus.changesRequestedState` + `MergeGate.evaluate` + `CodeBackend.requestReviewers` |
| Auto-merge verdict → UI          | `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift` (`AutoMergeSkipReason.state`, `publishAutoMergeVerdict`) → `Packages/CrowDaemon/Sources/CrowDaemon/SnapshotRPCHandlers.swift` (`list-sessions-live` → `auto_merge_state`) → `.../web/pr-glyphs.js` (`PR_AUTOMERGE_GLYPH`, `prAutoMergeGlyph`) |
| Direct-merge fallback            | `Packages/CrowEngine/Sources/CrowEngine/AutoMergePolicy.swift` (`shouldDirectMerge`, `directMergeGatesPass`, `reviewGatePasses`), `AutoMergeController+Attempts.swift` (`performDirectMerge`) + `CodeBackend.mergeNow`; per-repo opt-in `WorkspaceInfo.mergeWithoutReviewRepos` |
| Automation notification push     | `Packages/CrowDaemon/Sources/CrowDaemon/CrowDaemon.swift` (`wireTrackerAutomations`) + `EventHub.notifyFrame`             |
| Notification events + defaults   | `Packages/CrowCore/Sources/CrowCore/Models/NotificationEvent.swift`                                                       |
| Snooze (crow#1828)               | `Packages/CrowCore/Sources/CrowCore/Models/SessionSnooze.swift` (the rules) + `Packages/CrowEngine/Sources/CrowEngine/SessionSnoozeController.swift` (the 30 s check) + `Packages/CrowDaemon/Sources/CrowDaemon/SnoozeRPCHandlers.swift` + `.../web/session-snooze.js` |
| Catch up (crow#1829)             | `skills/crow-catch-up/SKILL.md` (the skill, twinned in `Resources/`, installed by `Scaffolder`) + `.../web/session-catch-up.js` (the menu item, row button and Manager it opens) + `ExperimentSpec.skillsCatchUp` |
| Chime / browser notification     | `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/notifications.js` (`onServerNotify`, `emitEvent`)                             |

## See also

- [Configuration](configuration.md) — full schema for `{devRoot}/.claude/config.json`, including `excludeReviewRepos`, `excludeTicketRepos`, `remoteControlEnabled`, and `managerAutoPermissionMode`.
- [Getting Started](getting-started.md) — first-launch setup that creates the config file these toggles write to.
- [Troubleshooting](troubleshooting.md) — what to do when an automation does not fire as expected.
