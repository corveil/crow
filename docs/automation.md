# Automation

Crow automates the boring parts of moving a ticket from "assigned" to "merged". This page is the single source of truth for what each automation does, how to turn it on or off, and where the toggles live.

## Lifecycle

A fully automated ticket walks through these stages:

1. **Assignment** — an issue is assigned to you. If it carries the `crow:auto` label *and* the **Auto-launch workspaces** toggle is on (off by default — #312), Crow auto-creates a workspace for it (#211). A `crow:explore` label on the same watcher bootstraps an exploration session instead (CROW-1149); if both labels are present, `crow:auto` wins.
2. **Workspace** — a git worktree is created, ticket metadata is captured, and the issue is moved to "In Progress" on the project board. For **GitHub** this is a Projects v2 status mutation; for **Jira** it transitions the work item to the status `jiraStatusMap` maps `In Progress` → (see [Jira status transitions](#jira-status-transitions)).
3. **Session** — Claude Code launches in plan mode with the issue context. Worker sessions inherit the configured permission mode; the Manager terminal can launch with `--permission-mode auto` (#189).
4. **PR open** — when Claude pushes the branch and you open a PR, Crow auto-suggests opening one if you forget (#213).
5. **Review** — repos that opt in get a review session auto-started when the PR turns reviewable (#209). The review board lets you batch-start and filter sessions (#207, #212, #220, #226, #231).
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

The `jira` server is configured **globally** in `~/.claude.json`'s top-level `mcpServers` (Docker stdio with `JIRA_URL` / `JIRA_USERNAME` / `JIRA_API_TOKEN`), so it is auto-loaded and trusted in **every** Claude Code session — worktrees, the Manager, and cron jobs. Crow therefore injects nothing: there is no per-session `.mcp.json` or `enabledMcpjsonServers` entry to write (CROW-528). The launched agent (and the `/crow-diagnose` and `/crow-workspace` skills) call the `jira_*` tools — `jira_get_issue`, `jira_create_issue`, `jira_update_issue`, `jira_transition_issue` (+ `jira_get_transitions`), `jira_add_comment`, `jira_get_user_profile` — instead of `acli`. `gh`/`glab` GitHub/GitLab task paths are untouched.

<a id="atlassian-mcp-headless-auth"></a>
**Headless auth — one-time setup.** The `jira` server authenticates with a **personal API token** via the `JIRA_*` env vars in its `~/.claude.json` entry. Create the token at <https://id.atlassian.com> → Security → API tokens and set `JIRA_URL` (your `https://<site>.atlassian.net`), `JIRA_USERNAME` (account email), and `JIRA_API_TOKEN`. The same global config serves the Manager and cron jobs, so no Crow-side credential is needed for the agent flow.

> **In-app status fetch.** The "Fetch from Jira" button in **Settings → Workspaces** (the #523 status map) calls Jira's REST API *directly from the crowd process*, which cannot use the MCP. That one feature uses a small **Settings → Automation → Jira (status fetch)** credential (`JIRA_USERNAME` + an `op://`/plaintext API token), stored in `config.json` as `jiraCredential`. It is unrelated to the agent-side MCP.

<a id="jira-status-transitions"></a>
**Jira status transitions (app-side).** The MCP above is *agent-side* (it lives in launched Claude sessions). Crow itself also moves a Jira work item through its workflow at three points the app owns — and those run **headless** (Manager, batch, cron), where no agent session is available:

- **Session start → mapped In Progress** — `/crow-workspace` transitions the work item as the worktree is set up (previously a no-op for Jira, so tickets sat in Backlog — #529).
- **Mark in review → mapped In Review** and **mark done → mapped Done** — the session menu's **Move ticket to In Review**, and **Finish** with its "Close the issue too" box ticked, and their `crow mark-in-review` / `crow mark-issue-done` verbs. Neither transition is automatic: nothing moves a board to In Review when a PR opens, so a session that never runs one of these leaves its ticket where it was (`crow resync-jira`, below, is the bulk repair).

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
- **Re-request review once changes are addressed** (CROW-921, on by default) — the one auto-respond toggle that types nothing. When a changes-requested PR's fix has landed and nobody has been asked to look again, the daemon calls `gh pr edit --add-reviewer` itself for each reviewer whose latest review is `CHANGES_REQUESTED`. It also asks the approvers again when only a [stale approval](#when-an-approval-goes-stale-crow1973) holds a PR set to Ship.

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

A PR set to Ship merges only on an approval of its head commit (see [The merge setting](#the-merge-setting)). GitHub moves an approval to the new head after some updates and not after others. GitHub doesn't document the rule, so this is what we observed on our own PRs in December 2026, not a guarantee:

| Update since the approval | Approval on the new head |
| --- | --- |
| Clean: a rebase or a merge of the base with no conflict, Crow's own branch update included | carried over in 14 of 15 PRs |
| A rebase with conflicts to resolve, or new commits | carried over in 0 of 31 PRs |

When it isn't carried over, the merge gate reports `approval-stale`. Once that is the **only** thing holding the PR, the daemon re-requests review from everyone whose approval went stale, once per head. While checks run or the branch conflicts it waits, because another push may be coming. It never carries an approval across itself: a person looks again.

It asks nobody while the agent is busy, on a draft, on a review session's PR, or while a review request is already pending. That last check reads GitHub, so a restart of `crowd` neither loses a request that is still owed nor repeats one that is pending. If one approver has already approved the head, the gate passes and nobody is asked. An App's approval is skipped, since only people are asked. A failed request is tried again on later polls, 3 attempts in all for a head. Both counts live in memory: if a reviewer answers a request with only a comment and `crowd` then restarts, they are asked once more. The same **Re-request review once changes are addressed** setting turns it off.

Only a PR set to Ship gets this. On Ask me or Hold a person decides the merge, and Crow asks nobody.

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
conflict, is now left alone when any of these is true:

| The PR | Log reason |
|---|---|
| It is on **Hold** ([the merge setting](#the-merge-setting)) | `skipped:hold-behind-only` |
| Its base branch doesn't require up-to-date branches, and the PR isn't set to merge | `skipped:up-to-date-not-required` |
| The [merge train](merge-train.md) acts in its repo, and updates it on its turn (crow#1983) | `skipped:merge-train` |

What doesn't change:

- **A conflict is always acted on**, whatever the setting or the base: rebased, or handed to the
  agent. When GitHub hasn't worked out whether there is one (`UNKNOWN`, common just after a
  merge, and always on GitLab), Crow asks git with `git merge-tree`. If git can't say either
  (it needs 2.38), the PR is updated as before, or left to the merge train where that acts, and
  the log says `conflict-check inconclusive`.
- **A failed `git fetch` is still a failure.** Crow leaves a PR alone only once git has said it
  is behind. Otherwise the attempt runs, retries and can raise **Rebase Stuck**, as before.
- **A PR set to Ship is updated as before**, unless the merge train acts there. One on Ask me follows its base's rule: it is
  updated only where the base requires up-to-date branches.
- **An old PR still goes to [`/crow-catch-up`](#old-prs-go-to-crow-catch-up-crow1811)**,
  on Hold or not: that check comes first. If the agent's answer still lacks the base's
  commits, the new head is then left alone by the rules above.

"Requires up-to-date branches" is GitHub's setting of that name, in a ruleset or in classic
branch protection, read at most every 15 minutes per base branch. GitHub also reports `BEHIND`
only when it is on. If Crow can't read it (classic protection is visible only to
administrators, and GitLab isn't asked), PRs are updated as before, and the log says so. A read
that failed is tried again after a minute.

A PR left alone gets no chip and no notification. Crow looks at it again on the next poll
after GitHub reports a conflict or its merge setting changes, and otherwise every 15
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

#### A remote that goes silent

A dropped connection can leave `git` waiting for an answer that never comes: its `ssh`
doesn't always notice. Crow stops a `git fetch` or `ls-remote` that has printed nothing for
2 minutes, and a `git push` after 10 (a repo's `pre-push` hook runs inside the push and may
be quiet for long). The limit is on silence, not on time. Crow runs git with `--progress`, so
a fetch that is moving data says so about once a second, and a slow link or a big repo is left
alone. Your `ssh` and git settings are used as they are. A local command, such as the rebase
itself, is never stopped.

- **The log says so once per attempt**: `failed (attempt 1/3, will retry): git fetch got no
  answer for 120 s in <worktree>, so Crow stopped it`. It counts as a failed attempt, so a
  third one in a row raises **Rebase Stuck**.
- **Other repos don't wait.** Each clone's git work has its own line, so a silent remote
  holds up only the pull requests of its own clone.
- **A push that was stopped may have arrived.** The next attempt's fetch tells. If it did,
  there is nothing left to do. If it didn't, Crow puts the branch back on the remote head it
  was rebased from and starts again, but only when nobody has committed on either side,
  during the update or since. An uncommitted edit is never overwritten: if one is in the way,
  Crow waits for a clean tree.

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

#### Old PRs go to `/crow-catch-up` (crow#1811)

A clean rebase doesn't prove an old PR still belongs. A PR that sat for weeks can rebase
without a conflict and pass CI onto a base where its problem was already solved, its code
moved, or a second way to do the same thing landed. Auto-rebase used to update it anyway.

Now, after the Crow-authorship check and before it rebases or merges anything, auto-rebase
asks how long the PR has gone without its base's newer commits. It measures from the oldest
commit on `origin/<base>`'s first-parent line that the PR head doesn't have, read from the
refs the behind-check just fetched. When that is more than
`autoRespond.modernizeAfterDays` (default **7**):

- **Crow doesn't update the branch.** It types one prompt into the session asking the agent
  to run `/crow-catch-up <pr-url> --strategy rebase|merge`, the skill's PR mode (it was
  `/crow-modernize` before crow#1985). It reads the PR's goal,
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
  `/crow-catch-up` records and pushes the branch on `origin`, where a fork's head isn't.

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
auto-merge's **Update branch** on a PR set to Ship, the CI queue's and the merge train's update before `ci:full`,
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

PR #312 gated the existing `crow:auto` label automation behind a single opt-in toggle. It is off by default: starting an agent because of a label needs an explicit opt-in, as `crow:merge` auto-merge does (#299).

- **Auto-launch workspaces for `crow:auto` labeled issues** — when on, Crow watches assigned open issues each polling cycle. If one carries the `crow:auto` label, crowd runs `start-work --unattended` on it ([Starting from a ticket link](#starting-from-a-ticket-link)) and strips the label so the trigger is one-shot. A `crow:explore` label on the same watcher runs `start-work --explore --unattended` instead (read/explain seed, no In Progress board move, no PR). `--unattended` (#1608) is there because nobody is watching when a label starts a session: the session embeds only comments from the repo's owners, members and collaborators (GitHub's `authorAssociation`), the signed-in user, and the issue's (or an existing PR's) own author, who can rewrite the body anyway. It shows a withheld line for each other comment, and is told to re-fetch comments and reviews only through filtered commands. A Manager finishing a failed setup reads them through the same filter, which returns an outsider's comment as its login and association with no body (#1689), so a comment someone outside the repo posts after the label goes on reaches neither the prompt nor the Manager. The board's own buttons and `crow work-on-issue` are attended and embed every comment, as before. If both labels are present, `crow:auto` wins and both are stripped. While off, the labels are intentionally left in place so a later opt-in still picks up the issue. Requires Crow to be running.

Backed by `AppConfig.autoCreateWatcherEnabled`. Issues in `excludeTicketRepos` are filtered before the toggle is consulted, so they remain ignored regardless of the setting.

### Starting from a ticket link

Every start from a ticket link runs [`crow start-work`](cli-reference.md#crow-start-work) in `crowd` (crow#1804, epic #1802; the only path since crow#1988). No LLM sets the session up, no Manager is involved, and nothing is typed into anyone's conversation: the primary Manager stays yours, whatever is being started. The entry points:

- an issue link in [New](#new-one-box-that-starts-anything);
- the Ticket board's **Cascade** on an epic, and its verb `crow work-on-issue --cascade` ([Cascading an epic](#cascading-an-epic));
- the Ticket board's **Start Working** and **Start Exploring**, single and batch, and their verbs (`crow work-on-issue`, `explore-issue`, `batch-work-on-issues`, `batch-explore-issues`);
- Scratch **Work** (`crow todo work`);
- MCP `start_work`, with its rate limit (3 an hour per grant) and its audit line, whose outcome is `dispatched`;
- the `crow:auto` / `crow:explore` watcher above, always `--unattended`.

Each call answers once its dispatch has started, because `setup.sh` can take longer than a client waits: `"route":"start-work"` and a `status` of `dispatched` (or `already_dispatching` when the same URL is already being set up). `crow work-on-issue --wait`, which New uses, answers when the setup has finished instead, with the session it made or the step that failed. A batch answers with one `results` row per URL. At most three `start-work` runs go at once, across every entry point. Each dispatch writes one `crowd-automation.log` line (`dispatch <origin> <url>: ok <session> (<name>)` or `: error <step>: <message>`, plus `cloned <path>` when the repo [had no clone](cli-reference.md#crow-start-work) and it made one), and a created session sends **Auto-Workspace Created**, naming it. A failure gets a Manager of its own (#1806), described next.

**When `start-work` fails** (any error it returns: the known ones are retried inside it), the primary Manager is never the fallback. Crow opens a fresh extra Manager, `setup <repo>-<number>`, the way `crow create-manager --prompt-file` does. Its brief has the URL, `start-work`'s error JSON (`step`, `message`, `partial`), and an instruction to finish with `/crow-workspace`'s full flow, passing `--session-id` when `partial.session_id` shows a session was already created. A label dispatch's fallback runs the skill `--unattended` too. The Manager is tagged with the ticket's workspace: the one `start-work` resolved (`partial.workspace`), else the one that claims the repo, else `defaults.managerWorkspace`. The log line ends `→ fallback Manager <id> (<name>)`, and the failure notification opens that Manager.

- **No workspace at all.** When none of those resolves, no session is created. The ticket's row on the Ticket board says where setup stopped and why there's no session, and a notification says the same. Set `crow defaults set --manager-workspace NAME` to give every unplaced ticket a fallback.
- **Already set up.** A `resolve_names` failure (the worktree exists, or another start is setting it up) opens no Manager, because it would collide. It gets the row and the notification.
- **An option the session can't take.** An `agent_options` failure (an agent this machine can't start, a model, effort or permission mode for a session that would run in a terminal, or one its agent doesn't have) is refused before anything is cloned or made, so there is nothing to finish and no Manager opens. Start it again without the option.

The row shows a failed dispatch until the next dispatch of the same URL or a `crowd` restart, and only while no session is linked to the ticket. **Start Working** stays on it, and a fallback Manager gets a **Go to** button. `crow list-tickets` carries the same thing as `dispatch_error` (`step`, `message`, `fallback_manager_id`, `fallback_manager_name`, `no_fallback_reason`, `at`). See [ADR 0041](adr/0041-deterministic-dispatch-primary-manager-not-a-target.md).

`/crow-workspace` with one ticket URL is a thin wrapper over the same code: it runs `crow start-work`, reports the result, and on success makes no `gh` call of its own. It runs its full LLM flow only when `start-work` fails, or when a fallback Manager's brief says it already did. With several ticket URLs it runs one `start-work` per URL, one at a time, and reports once at the end. Natural-language and multi-repo asks keep the full flow.

**The dispatch log** lists what each start came to, newest first: the URL, when it finished, where it came from (New and the board, `crow:auto`, `crow:explore`, Scratch, MCP), and the session it created (linked) or the step that failed, with the fallback Manager it was handed to (#1806) or why there is none. It is a page of its own: **Log** at the top of the Ticket board, or `#/dispatch-log`. [`crow dispatch-log`](cli-reference.md#crow-dispatch-log) prints the same. crowd keeps the last 200 entries in `~/.local/share/crow/dispatch-log.json`, across restarts.

**The Manager as a list of what is open** is a [trial](trial-flags.md): `crow flag on manager.openList`, or Settings → Experimental → Trials. **Manager** in the sidebar then opens `#/manager` instead of the primary Manager's conversation. The page has the starts that failed, each linked to the Manager Crow opened to finish it, and every open session under Needs you, Working and Later. A failed start leaves the list when the link starts, when that Manager is finished or deleted, or, with no Manager to take it, after 7 days. How a link starts is the same either way, and nothing is locked: **Open conversation** opens the primary Manager's conversation, and so do the session switcher, notifications and direct links.

Until crow#1988 this was an experimental flag (`deterministicDispatch.enabled`, `crow automation set --deterministic-dispatch`), which also locked the primary Manager. Both are gone: a value left in `config.json` is ignored. See [ADR 0048](adr/0048-one-new-box-and-one-path-for-ticket-links.md).

### Cascading an epic

A cascade works through an epic in waves: the sub-tickets that depend on nothing first, then the next ones once those pull requests have merged. It runs in a **work session of its own**, the cascade session, never in a Manager. Each sub-ticket it starts is a session under it, so the sidebar has one row for the epic with its tickets below.

Start one with **Cascade** on the epic's card of the Ticket board, with `/crow-cascade-epic <epic link>` in [New](#new-one-box-that-starts-anything) or in any Manager, or with:

```bash
crow start-work --cascade --url "https://github.com/corveil/crow/issues/1802"
```

- **What it is.** An ordinary [start from a ticket link](#starting-from-a-ticket-link) whose ticket is the epic, named `{repo}-{number}-cascade-{slug}`, in a worktree of its own. The epic is assigned to you and moves to In Progress, as any ticket you start does. The session follows the `crow-cascade-epic` skill. It writes no code and opens no pull request, so Crow never links one to it by itself, even when a sub-ticket's pull request names the epic.
- **Its children.** Each sub-ticket's session has the cascade session as its `parent_session_id`. They are full ticket sessions, set up by `setup.sh`, so the limit on children made with `spawn-child` doesn't count them, and they send no [child notices](#child-sessions): the cascade watches the pull requests itself.
- **Flags.** What you type after the link goes along: `--gate human|auto`, `--reviewer <login>`, `--wave <n>`, `--dry-run`, `--explore`, `--no-comment`. Any other is refused before anything is made.
- **What it does without asking.** `setup.sh --cascade` pre-approves, in the session's worktree, the reads, launches and merge settings of a cascade that goes well, and writes to `{devRoot}/crow-cascades/`, where it keeps its plan and prompts. So with Claude Code a wave launches without asking, in any permission mode but plan. GitLab reads are covered for the hosts your workspaces name when the cascade starts. Editing a pull request, `crow send` to a coder, and every `crow` verb that can print a gateway key ask.
- **The ticket comments.** The comment it posts on each ticket asks first, once the wave is launched and watched. Until you answer, the next wave doesn't launch, even when this one's pull requests have merged. To run with nobody there, add `--no-comment` or use auto mode. A pull request that says `Part of #N` and was opened before that comment counts only while its session exists, so keep the session until the epic is done.
- **Permission mode.** It starts in the mode your work sessions start in, plan by default: the wave map is the plan you approve. A Manager starts in auto mode. For the same here, pick **auto** in New's agent control, or pass `--permission-mode auto` (SDK runtime only).
- **Whose comments it reads.** Only those of a repo's owners, members and collaborators, the ticket's author and you, on the epic and on each ticket, however the cascade was started. Anyone can comment on a public ticket, and this session acts without asking. On GitLab and Jira it reads none. The descriptions are read as they are.
- **One per epic.** While the epic has a cascade session, even a completed one, the board shows **Go to Cascade** instead, and New opens it: its worktree is still there, so a second would be refused. Delete it to start over. A cascade an older Crow started in a Manager stays there and is reached the same way.
- **The end.** Crow doesn't complete the session while a child is live. Once the epic closes, it completes like any session whose ticket closed.
- **When the setup fails**, the usual Manager opens. Its brief says to fix the cause and run `crow start-work --cascade` again, and never to run the cascade itself.

See [ADR 0051](adr/0051-an-epics-cascade-runs-in-a-work-session.md).

### Auto kick-off

Off by default (#1608). When on, each round of the [backlog brief](../skills/crow-backlog-brief/SKILL.md) labels `crow:auto` on up to `dailyLimit` tickets in any 24 hours that pass the brief's written litmus, and the watcher above starts their work sessions. Every other ticket still goes to the operator as a card. The litmus, approved by the founders, is in the skill under **Phase 2b → The litmus**. In short: a diagnosed ticket that meets the [ticket standard](ticket-standard.md), labelled `triaged`, at `high` confidence, shaped as one ticket or a wave-1 sub-ticket, with no `security`, `migration` or `breaking` label, not assigned to someone else, written and commented on only by the operator or the repo's owners, members and collaborators, nothing in flight, and a study that agrees. A ticket filed from outside never starts on its own, even once it is triaged, because its author can still rewrite it.

- **Needs the watcher.** The label only starts a session while **Auto-launch workspaces** is on, so the brief labels nothing while it is off and says so on its page. The watcher only sees issues assigned to the account `gh` is signed in as, so the brief assigns its operator to an unassigned ticket before labelling it, and labels nothing when `gh` is signed in as someone else. It never labels a ticket in a repo that `excludeTicketRepos` hides from the watcher.
- **Re-checked before labelling.** The brief re-reads each ticket on GitHub (its labels, author, commenters and the open PRs that would close it, plus any open PR in a configured repo that names it) and runs the litmus again right before it adds the label. It holds a lock so two briefs can't spend the same limit.
- **Memory-gated.** Like the brief's own kickoffs, it labels nothing while free memory is under `kickoff.min_free_pct`, and at most `kickoff.wave_size` in one round, since the watcher starts every label in one poll.
- **Logged.** Each label, with its round, reason and the litmus it passed, goes on the brief's page (**Started automatically**) and to `{devRoot}/.claude/backlog-brief/auto-kickoff.jsonl`. The 24-hour limit counts that log, across every brief.
- **Off leaves the rest alone.** Turning it off stops the labelling and nothing else.

Backed by `AppConfig.autoKickoff` (`enabled`, `dailyLimit`, default 3, 1–25). `crow automation set --auto-kickoff-enabled true --auto-kickoff-daily-limit 3`. Crow itself never applies the label; the brief does.

### Review in progress

While a Crow review session runs, the daemon can say so on the PR with a `crow/reviewing` commit status on its head commit: "Review in progress", then "Review finished" when the review completes, is deleted, or is reaped. Off by default. Other Crows read who set it and show "being reviewed by @x" on the author's PR row and on the review board. The review clone never writes it. A reviewer without write access to the repo gets no status; the review still starts. A re-review keeps it across the handoff. Only the machine that set it last ends it, so one Crow doesn't clear it while another is still reviewing.

- **It never holds or starts anything.** The status is always `success`, so a Crow that quits mid-review doesn't leave the PR waiting, and Crow doesn't count it as a check: a head where nothing else has reported still reads as having no checks. GitHub starts no `pull_request` workflow for a commit status. Only a workflow that listens for `on: status` would run.
- **Each board poll puts it right.** A status stays on its commit, so after a push during a review the reviewer's Crow sets it on the new head. It also ends one it left behind, once that review is over.
- **It says which review it is.** Its link is the PR, followed by `#crow-reviewing-` and a short hash of the machine's id. So one account can run Crow on [two machines](dispatch.md), and neither ends the other's review. Two PRs with the same head commit share one status, and only the PR it names reads "being reviewed by". If both are under review, the second shows once the first ends.
- **A machine that never comes back leaves its status up.** No other Crow ends it. It goes with the next push, or with the next review of that PR.
- **It used to be a `crow:reviewing` label** (crow#1975). GitHub sends an event for every label change, so on a repo that gates its suite on `ci:full`, each review restarted the suite twice. Older Crows still write the label, and Crow still reads it. That means every reviewer's Crow has to be updated before reviews stop restarting suites, and an older Crow doesn't see a newer one's reviews.
- **Old labels are cleaned up.** Crow takes off the `crow:reviewing` labels your account left, once no review of yours is running there, and stops looking when none are left. A PR that has `ci:full` keeps its label until `ci:full` comes off or the PR closes, because removing any label would restart the suite. Until then it may still read "being reviewed by" you.

Backed by `AppConfig.reviewInProgressLabelEnabled`. `crow automation set --review-in-progress-label true`. Both keep their names from when it was a label.

### Reviewing your own PRs

GitHub refuses an approval or a change request from a PR's author (CROW-1766), so a Crow review of a PR your own `gh` account wrote can't post a verdict. List the repo in a workspace's `selfReviewRepos` (**Settings → Workspaces → Self-review repos**, or `crow workspace edit --workspace <name> --self-review-repo owner/repo`) and such a review posts its body as a comment review instead, and records the verdict as the `crow/review` commit status on the commit it read: `pending` while it runs, then `success` for Approve or `failure` for Request Changes. A commit pushed during the review gets no `crow/review` from it. See [`crow review post`](cli-reference.md#crow-review-post).

**In any other repo Crow never starts a review of your own PR** (crow#1916), whoever asks: `crow start-review`, the Reviews board, an agent's MCP `start_review`. The kickoff compares the PR's author with the account `gh` is signed in as, and refuses before it creates a session, clones, marks the PR or counts a round. It refuses too when it can't read the author or the account. `crow start-review` exits non-zero with the reason, and `crowd-automation.log` has it as `[ReviewKickoff] error`. A work, review or job session can't change `selfReviewRepos` through `crow workspace add` or `edit`; Settings, your own terminal and Manager sessions can.

In a listed repo Crow also starts those reviews and acts on them (CROW-1767):

- **Kickoff.** Each poll, every open, non-draft PR that one of your live work sessions opened or a Manager has linked, in a listed repo, gets a review session for its head commit. Nobody is asked to review: GitHub never lists your own PR under `review-requested:@me`, so the kickoff reads the viewer's own PRs instead. It runs through the same queue and round logic as a requested review, so a head is reviewed once, and a push retires the old round and starts a new one on the new head. A head that already has a `crow/review` verdict isn't reviewed again, even after a daemon restart. The `autoReviewRepos` list isn't involved, and the review board's groups are unchanged.
- **Merge gate.** For a PR set to Ship in a repo that is also on a `mergeWithoutReviewRepos` list, the merge (see [Auto-merge](#auto-merge)) also requires the head's `crow/review` to be `success`. A missing, pending, failing or errored status (the review stopped before a verdict) holds it, and the ⛙ chip says which: no review has reported on the commit yet, the review is still running, or it requested changes. A PR a human approved needs no `crow/review`. This holds whatever GitHub reports about auto-merge: Crow checks the gate and merges the head it checked itself, so the older `holdMergeForSelfReview` workspace setting (crow#1896) no longer does anything.
- **Auto-respond.** When `crow/review` turns `failure`, the work session gets a changes-requested prompt pointing at the review comment, behind the same **Respond to changes requested** toggle. Its next push gets a fresh review. A failing `crow/review` doesn't also count as a failing check, so **Respond to failed checks** stays quiet about it.
- **Round close.** A requested review's round ends when you submit an approval or a change request, but a self-review can only post a comment review, and a comment review never ends a round (CROW-945). So for your own PR in a listed repo, the round ends when `crow/review` turns `success` or `failure` (CROW-1770): the next poll completes the review session, ends `crow/reviewing`, and takes the PR out of the review board's **In review** group. Only a verdict on the commit that session reviewed counts, and only one set after the session started, so an earlier round's verdict on the same commit doesn't close a review you start again by hand. A `pending` or missing `crow/review` leaves the round open. A push during the review leaves it to the kickoff, which retires the round and reviews the new head. Someone else's PR in a listed repo, and any PR outside one, is unchanged: a review requested of you ends on your own approval or change request, never on the author's `crow/review`, and a comment review still leaves the round open.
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

In a repo where the [merge train](merge-train.md) acts, the train merges and none of this section's watcher does. Everywhere else, one toggle lets Crow merge the PRs you set to **Ship** ([the merge setting](#the-merge-setting)). Off by default.

- **Merge PRs set to Ship** — when on, Crow looks at each session's linked PR on every poll. When it is set to Ship, a commit carries a `Crow-Session: <uuid>` trailer matching a known Crow session, and [the merge gate](#the-merge-gate) passes, Crow squash-merges it and deletes the branch. The merge is pinned to the head the gate checked (`--match-head-commit`): after a push GitHub refuses it, nothing merges, and the next poll checks the gate on the new head.

Backed by `AppConfig.autoMergeWatcherEnabled`. Hand-written PRs without the Crow trailer are never merged: the session's ⛙ chip says so. Add a commit with the trailer, then run `crow retry-auto-merge --session <uuid>`, or press **Merge PR**.

A work session's trailer comes from its worktree (`crow start-work` and `setup.sh` install a commit hook there). A Manager has no worktree of its own, so Crow passes git a `prepare-commit-msg` hook in the Manager's environment (crow#2089). It works in a repo or worktree Crow has never seen, beside the repo's own hooks, and writes nothing into the repo. In a worktree that belongs to a session, that session's own hook names that session. A commit that the Manager only moves, with a rebase, a cherry-pick or `git commit -C`, keeps its message, so a branch someone else wrote stays theirs. The hook also adds nothing to a new commit made while a rebase is stopped halfway, because git doesn't tell it apart from a replayed one. The hook needs git 2.54 or newer; a Claude Code Manager also gets the trailer from its own settings file, which needs no hook. A Manager that was running before you updated Crow, or before you turned `attributionTrailers` on, gets it at its next launch.

Crow creates the `crow:merge` label in the repo when it first needs it.

Before crow#1977 Crow armed GitHub's own auto-merge (`gh pr merge --auto`) in repos that allow it, and GitHub merged on its own rules. Crow now arms nothing and always checks the gate itself. In a repo whose branch protection requires no review, a PR on Ship therefore waits for an approval that `--auto` didn't wait for, unless the repo is listed under **Merge without a review**. **A repo with no CI can't use Ship**: the gate needs at least one passing check, so a PR no check reports on waits, and the chip says to merge it on GitHub. A PR an earlier Crow armed stays armed while it is on Ship; moving it to Ask me or Hold turns that off. If its auto-merge is turned off on GitHub, Crow notices on its next poll and merges it like any other Ship PR.

When the watcher can't act, it says so (#888):

- The session's PR pill carries a tinted ⛙ chip — orange (waiting, or will retry), purple (Crow merged it), red (permanently blocked), grey (the watcher is off) — with the full reason in its tooltip and `aria-label`.
- A permanent block also fires an **Auto-Merge Blocked** notification, once per PR rather than once per poll.
- `crow set-autonomy … ship` and `crow add-merge-label` still set Ship and return `ok: true`, but add a `warning` field when that can't lead to a merge.
- A merge GitHub refuses because the PR's head or its base just moved, or because the PR isn't mergeable at that moment, is tried again on the next poll, after the gate has passed again. Two Ship PRs that merge into one base at the same time can cause that. So is one that failed because GitHub, the network or the rate limit was down (crow#1983). Any other failed attempt gets three tries on the same commit, a poll apart; then Crow gives up on the PR and says so.
- **It adds `ci:full` where nothing else does** (crow#1983): to a Ship PR whose review passes and that lacks only the suite the label starts, once per commit, unless the CI queue is on and takes the PR. A failure is retried the same way. The [merge train page](merge-train.md#who-adds-cifull) lists who adds the label when.
- A block is remembered until `crowd` restarts, so fixing the cause doesn't by itself bring the PR back. Once you've fixed it, `crow retry-auto-merge --session <uuid>` (or `retry_auto_merge` over MCP, scope `sessions:status`) clears what the watcher remembers about that PR and re-evaluates it at once, with every gate re-run on a fresh fetch (CROW-1793).
- **Merging without a review** (CROW-1763). A repo nobody reviews reports an empty `reviewDecision`, so by default Crow never merges there: the PR sits with the ⛙ chip saying Crow is waiting for an approval, and once the PR is green the chip names the command that opts the repo in. To opt a repo in, list it in its workspace's `mergeWithoutReviewRepos`, from **Settings → Workspaces → Merge without review** or with `crow workspace edit --workspace <name> --merge-without-review-repo owner/repo` (repeatable, and it replaces the whole list). Entries use the same `owner/*` glob syntax as `autoReviewRepos` and match the PR's base repo, case-insensitively; a repo listed in any workspace counts. For a listed repo the gate also accepts an empty `reviewDecision`, and only the review rule changes: `CHANGES_REQUESTED` and `REVIEW_REQUIRED` still refuse, so does any latest review that requests changes, and so does **any pending review request**: GitHub hides a change request from `latestReviews` once its author is re-requested, so Crow can't tell that apart from a fresh request, and a repo that merges without review shouldn't be asking for one. Crow only takes this path once it has read the PR's reviews. Every other gate stays. It also requires at least one check to have reported, because a repo without branch protection has nothing that says which checks matter. If the repo is also on a `selfReviewRepos` list, an unreviewed PR also needs its head's `crow/review` to be `success` (CROW-1767, see [Reviewing your own PRs](#reviewing-your-own-prs)).

### The merge gate

The rule for merging (open, not a draft, `crow:merge` or [Ship chosen while it had `ci:full`](#the-merge-setting), `MERGEABLE`, checks `SUCCESS`, `CLEAN`, and the review rule with its merge-without-review and self-review relaxations) is written once, as `MergeGate` in CrowEngine (crow#1817). The watcher, the merge train, the operator's **Merge PR** and the CI queue all ask it, and [`crow merge-gate --pr <url>`](cli-reference.md#the-merge-setting-crow-merge-gate-crow-set-autonomy-crow-mark-wip) prints its answer, `{pass, reasons}`, without writing anything. A PR on Ask me or Hold never passes it.

Who asks decides what counts as an approval:

- **A PR set to Ship** is judged on the unattended rule by every automated reader: the watcher, the merge train, `crow merge-gate` and the CI queue, so they give one answer. A PR outside your 50 most recently updated, or in an organization behind SAML sign-on, reaches the watcher without its reviews; once nothing else holds it, Crow reads that PR whole and judges it then. An approving latest review counts even while GitHub's review decision stays empty, as in a repo that requires no review. It counts only if it was given on the PR's head commit (`approval-stale` otherwise), and not while a review request is pending (`review-request-pending`): GitHub hides a change request from the latest reviews once its author is re-requested. A clean update usually keeps the approval; a conflict rebase or a new commit doesn't, and Crow then asks the approvers again ([When an approval goes stale](#when-an-approval-goes-stale-crow1973)).
- **Merge PR** keeps the board's rule: an approving latest review counts, on whatever commit. A person pressing it is the step the unattended rule stands in for. It ignores the merge setting and the label. Where the merge train acts, it [puts the PR at the front](merge-train.md#merge-pr) on the unattended rule instead.
- **A PR no session of this Crow owns** counts `reviewDecision == APPROVED`.

All of them follow the repo's `mergeWithoutReviewRepos` and `selfReviewRepos` lists: an unreviewed PR in a listed repo passes on the conditions above. Otherwise the CI queue would wait for an approval that GitHub never records on a self-reviewed PR (crow#1909).

### The merge setting

Each PR a session owns has one setting that says who merges it (crow#1977):

| Setting | What Crow does |
|---|---|
| **Ship** | Merges the PR once [the merge gate](#the-merge-gate) passes. |
| **Ask me** | Never merges it on its own. Once it is approved (or green, in a repo that merges without a review), the session shows as needing you, in the sidebar and the Inbox, with **Ship** and **Hold** buttons. |
| **Hold** | Leaves it alone: no merge, no branch update for being behind, no full test suite, no place in the CI queue. |

The setting shows as a word on the session's sidebar row (once it has an open PR) and in the session header, on desktop and phone. Click it to change it, or run `crow set-autonomy --session <uuid> ship|ask|hold`. **Merge PR** works on any of the three: it is you merging. Where the merge train acts, it sets the PR to Ship.

**Where a session starts.** The first of these that applies:

1. The setting someone chose: `crow new-session --autonomy`, `crow set-autonomy`, or the web UI.
2. Its PR already carries `crow:merge` when Crow first sees it: Ship.
3. It has no ticket, and its workspace lists the repo in `fullSendRepos` (`crow workspace edit --workspace <name> --ship-repo owner/repo`): Ship.
4. Its workspace's default: **New sessions start as** in Settings → Workspaces, or `crow workspace edit --workspace <name> --default-merge ship|ask|hold`.
5. Ask me.

The workspace is the folder the session's worktree sits in; another workspace's lists and default don't count. Crow stores the setting when it first sees the PR, so changing a default later doesn't move a PR that is already open. Review sessions have no setting. `/crow-cascade-epic` sets each session's at kickoff: Ask me for its human gate, Ship for its auto gate.

**A Manager's PR** (crow#2089). A Manager has a setting while it has a PR linked (`crow add-link --type pr`), and none without one. It starts as Ask me, whatever `fullSendRepos` or the workspace's default says: only your choice, or `crow:merge` on the PR, makes it Ship. The setting belongs to that PR, so linking another one starts at Ask me again. Three things differ from a work session's PR:

- **Crow types nothing about the PR into a Manager by itself**: no changes-requested, failing-check or conflict prompt, no word on its setting, and no auto-rebase of its branch. The buttons in the Manager's header do that when you press them. A Ship PR's branch is still updated on GitHub when being behind is all that stops the merge, as for a work session.
- **A merged PR doesn't finish the Manager.** It stays open, and its merge setting goes away.
- **Its commits get their `Crow-Session` trailer from the Manager's own launch**, not from a worktree, while `attributionTrailers` is on. [Auto-merge](#auto-merge) says how, and what it needs.

**The `crow:merge` label mirrors the setting**, both ways. Crow puts it on a PR set to Ship, drafts included, and takes it off any other. When a person adds it on GitHub the PR becomes Ship; when a person removes it, Ask me. Crow tells the two apart by remembering the label it last saw, and it ignores a mismatch for three minutes after it wrote the label itself, because GitHub's answer can lag. A setting you choose in Crow is newer than any label already on the PR: Crow writes the label each time, so one added on GitHub a moment before you chose Hold comes off. The label still means something with the watcher off: the setting is mirrored either way, but nothing merges. A GitLab MR has a setting and no label.

**Crow doesn't add the label while the PR has `ci:full`.** On a repo with a label-gated suite, GitHub starts the whole suite again for any label change, so choosing Ship on a green PR would throw its result away and wait for a second one. Crow merges such a PR on its stored setting, with every other gate unchanged. Until it merges, only Crow shows that it will: GitHub shows no `crow:merge`, so nobody can call the merge off there by removing it, and another person's Crow sees no label. Crow adds the label if `ci:full` comes off first. A PR set to Ship before it gets `ci:full` has the label as usual. Taking the label off (Ship to Ask me) isn't put off, and does start the suite again: a leftover `crow:merge` could have another Crow merge the PR. Moving to Hold takes `ci:full` off first, so that starts none.

Two limits of the label:

- Crow can't tell who used your GitHub account. An agent that runs `gh pr edit --add-label crow:merge` looks like you adding it, so its PR becomes Ship. The agents' text tells them not to, and the merge gate still needs an approval.
- With two Crows following one PR, each reads the other's label change as a person's.

**Two sessions on one PR** share its setting (two sessions on one branch, for example). Changing it in one changes it in both. When a session links a PR another one already has, a setting someone chose beats a default, and of two choices, or two defaults, the stricter one applies: Hold, then Ask me, then Ship. So a workspace that starts sessions on Ship can't take a PR off Hold.

**When GitHub refuses the change.** Crow retries on each poll. After three failures in a row the session's ⛙ chip says **Setting not applied**, with the reason, and Crow tries every ten minutes until it gets through. `crow retry-auto-merge --session <uuid>` tries at once.

**Hold and the full suite.** Moving a PR to Hold takes `ci:full` off it, and the merge train and the CI queue leave it out. An approval adds no label. A reviewer whose Crow is older than crow#1983 may still add `ci:full` and start one suite: the Crow that owns the session takes the label off on its next poll, so later pushes start none. It does the same to a label you add by hand: to run the suite, move the PR to Ask me first.

**What the agent is told.** crowd gives the session's agent the contract of its setting (the seed): what the setting means, that the choice is yours, and, on Ask me and Hold, to run `crow mark-wip` once when someone pushes back, which turns the PR into a draft titled `WIP: …`. It goes the way auto-respond's prompts go, typed into the agent's terminal or queued for an SDK session, and waits while the agent can't take one. Each setting's contract goes once, when the setting first applies or changes, and across restarts too. A session with a ticket that merely starts as Ask me gets none, since its own prompt covers its PR. Nobody has to pass the `seed` field of a reply on.

**An agent can tighten its own setting and can't loosen it.** Inside a session, `crow set-autonomy` and `crow add-merge-label` may move that session's PR from Ship to Ask me to Hold, and are refused the other way. That guard trusts the `$CROW_SESSION_ID` the CLI sends, so it stops an agent following an instruction, not one set on getting round it.

**Coming from full-send and full-stop** (crow#1817). The first start of this version moves each stored mode once: full-send becomes Ship, a full-stop someone chose becomes Hold, and a full-stop a ticketless session only had by default becomes Ask me. `crow set-autonomy send|stop` and the other old words still work. The older field stays in the store for an older Crow to read, with Ask me and Hold both written as full-stop, so an older build that runs on the store afterwards merges nothing it shouldn't. If you then come back to this version, what was Ask me may read as Hold.

### Child sessions

Crow's automation follows one PR per session: the PR link is what the status responder, the auto-merge watcher, the merge setting, the review rounds and completion all read. A second PR opened from the same session has no link, so nothing babysits it. `crow spawn-child` (crow#1823) hands that PR to a **child session** of its own instead. The agent in a session runs it, or the operator does; MCP callers use `spawn_child` (`sessions:spawn`).

- **New work**: `crow spawn-child --repo <repo> --task "<what to do>"` makes a worktree on `feature/<slug>` off the repo's default branch and starts an agent with the task as its first message. When it opens its PR, Crow links the PR to it by its branch, as for any ticketless session. With no ticket to say why the PR exists, the first message tells the child to write the PR body itself, not with `gh pr create --fill`: the task (quoted, or summarized if it is long) and how it verified the change ([ADR 0039](adr/0039-a-thread-needs-no-ticket.md) rule 5). Review can send the PR back for lacking either.
- **An open PR**: `crow spawn-child --pr <url>` checks out the PR's branch and gives the child the PR as its `pr` link from the start, stored as GitHub gives the PR's URL, whatever case the URL was typed in. If the parent has the branch checked out in one of its other worktrees, the child takes that worktree over (its row moves to the child; the files stay where they are), and the answer's `warning` tells the parent to stop editing, committing or pushing there. A fork's PR, a closed PR, a PR another live session holds and a branch checked out anywhere else are refused.

A child's name (`--name`, or one made from the task or the PR) can't be another session's: its prompt file, `.claude/prompts/crow-prompt-<name>.md`, would overwrite that session's. A taken `--name` is refused; a made-up name steps to the next free suffix for a task, and is refused for a PR (pass `--name`). A refusal means nothing was created. That holds even when the worktree's `.claude/settings.local.json` can't be written after the session row exists: the child's commits would lack its session trailer, so Crow takes the session, its PR link and any taken-over worktree back, and the error names the file to fix before spawning again.

The child is a work session with no ticket, so its PR gets the same babysitting as any session's: auto-respond to changes-requested reviews and failing CI ([#214](#214--auto-respond-to-pr-status-changes)), the auto-merge watcher and the [merge gate](#the-merge-gate), and completion when its PR merges or closes (#1815, see [Lifecycle](#lifecycle)). As a ticketless session it starts as Ask me ([the merge setting](#the-merge-setting)) unless its workspace says otherwise.

The child runs Claude Code on the [SDK runtime](agent-runtime.md), so the SDK runtime must be on for work sessions (`crow agents set --sdk-runtime true --work-runtime sdk`). It takes the parent's model and effort when the parent runs Claude Code, and the work sessions' permission mode, except that it never starts in auto unless its parent is in auto (it starts in plan instead). It records its parent (`parent_session_id` in `crow list-sessions`). A parent may have 5 live children from `spawn-child` (`crow defaults set --max-live-children N`, 1 to 50); a sixth is refused with the list of live ones. Other sessions that record it as parent, such as the tickets a Manager starts, don't count. Both first messages end with the same rule: one session, one PR, and `crow spawn-child` for the next one.

**The parent shows its children, and waits for them** (crow#1830). A child is any session whose `parent_session_id` names the parent: one from `crow spawn-child`, or one the parent's agent started another way ([session lineage](cli-reference.md#session-lineage)). The primary Manager is no one's parent here. An extra Manager the session handed work to (`crow create-manager`, `crow todo explore`) is a child too, nested under the session's row and with a chip in its header, but the parent never waits for it: a Manager doesn't complete by itself.

- **Chips.** The parent's sidebar row and its session header show one chip per child after the parent's own PR badge, oldest first. A child with a PR gets a chip colored and glyphed like that child's own badge (checks, review, merged), with a dashed border; one with no PR yet gets a plain chip with its status pill. The tooltip names the child, and a click opens it. Past four children, the rest fold into **+N**, which lists them. `crow list-sessions` carries the same data as `children` on the parent's row.
- **Waiting on N.** An SDK parent whose own run has ended while a child other than a Manager is live (not completed or archived) shows a **Waiting on N** pill in place of Unread or an idle row, and its tooltip lists those children and their states. Its own approval, question, run or red state still shows first. Its unseen completion shows once its last child finishes. A waiting parent sits with the running sessions under [Working](#the-sidebars-four-sections). Its children are [nested](#nested-sessions) under its row, and folded they show the most urgent of them. A child that is itself waiting on children of its own reads **Waiting on children** on its parent's chip.
- **Completion waits.** Auto-complete doesn't complete a parent with a live child, other than a Manager, when its own PR merges or closes, or when its ticket closes; crowd logs the hold once. A review session's verdict and a job's finished run still complete it as before. On the first poll after its last child completes or is archived, it completes, if its own evidence still holds. A GitHub ticket stays in the board's closed-issue search for about a day, so crowd remembers the closed ticket a hold was decided on: the parent completes on the first poll after the hold ends, however its last child goes (completed, archived or deleted). For a ticket-only parent whose ticket isn't in that search (a hold that began before crowd restarted), crowd reads the ticket's state directly (`gh issue view --json state`) while it has children, running or finished, so one set back to active after its children finished completes again, as a PR-linked session does. An open ticket that isn't assigned to you is read again every 10 minutes at most. Completing it by hand still works: `crow set-status --session <id> completed` answers with `live_children`, the number still running (Managers included), and leaves them running.

### Child notices

A parent hears from its children without anyone relaying it (crow#1831). crowd sends a **child notice** to the parent when a child's run ends with no request open, when its run fails, when its PR merges or closes (as the board poll completes it), and when it waits on a question or an approval for the operator. A child's CI failures and review comments still go to the child alone, through [auto-respond](#214--auto-respond-to-pr-status-changes).

```text
[crow] Child `api-retry-backoff` (<id>): PR #12 merged. `crow get-session --session <id>`
[crow] Child `infra-terraform` (<id>): run ended, then PR #3 merged. `crow get-session --session <id>`
[crow] Child `db-migration` (<id>): waits on an approval from the operator (Bash). `crow get-session --session <id>`
```

- **Coalesced.** At most one notice waits per parent, one line per child with news since its last line. A child's events before the parent takes the notice merge into its line, in the order they last happened, so the line ends with its latest state. One child adds at most one line per 10 minutes (`crow defaults set --child-notice-minutes N`, 1 to 1440); later news from it waits for the next notice after that.
- **Delivered like your own message, in queue mode**, through the parent's input route (origin `child_notice`). An SDK parent whose turn runs gets it once the turn ends; one with an open approval or question gets it once that is answered, including a question its runner went away on, which your next message answers; one at its usage limit waits. A parent whose runner is stopped or parked is resumed by id first, on the same conversation, as your own message would. A terminal parent gets it typed into its managed terminal, as auto-respond's prompts are: once its agent is running (not at a shell) with no permission prompt open. Crow can't tell a terminal agent's turn from its prompt, so that doesn't wait for a turn to end.
- **A Stop sticks.** After you press **Stop** or **Force stop** on a parent (or run `crow interrupt`), its notice waits until the next message from you, another session or MCP reaches it, so a notice never starts the turn you just stopped, nor a runner a Force stop left down. News that comes in meanwhile joins the waiting notice. The same goes for a parent whose runner kept crashing and that Crow [left stopped on the SDK runtime](agent-runtime.md#crowd-restarts-and-runner-crashes): its notice waits until a message from you or another session starts it.
- **Held in memory.** crowd keeps the waiting news and two of the holds above (a Stop, and a question its runner went away on) in memory only. A crowd restart forgets news that hadn't gone yet and ends those two holds, so news that comes in after the restart can start the next turn of a parent you stopped, or of one whose question you haven't answered yet.
- **Always current.** A child with several questions or approvals open has them all on its line (`waits on 2 approvals from the operator (Bash, Edit)`). One that is answered (or expires) before the parent takes the notice leaves it, and the line says the child waits for as long as any of them is open. A run that ended or failed leaves the line once the child starts another turn, so a line never says the run ended while the child works. Both are checked again as the notice goes, against the child's event store and its runner. A question whose runner went away, which you answer with an ordinary message, isn't news, since Crow can't tell when it is answered: the cut run's "run failed" says the child stopped, and its later runs are news as usual. A child with nothing else to say has no line, and a notice with no lines isn't sent.
- **Only to a parent that can use it.** An archived or deleted parent gets nothing: the news is dropped, and crowd logs that. A completed parent's conversation is resumed for it.
- **Only from children `spawn-child` started with notices on.** `crow spawn-child --no-notify` (`notify: false` on the RPC and on MCP `spawn_child`) turns them off for one child. A session that only records its parent sends none.

crowd logs one line per notice: `[ChildNotice] parent=<id> children=<ids> events=<kinds>`, the kinds among `run_ended`, `run_failed`, `pr_merged`, `pr_closed`, `question` and `approval`.

**Stopping and archiving with the parent.** These reach the parent's live children `spawn-child` started (with notices on or off), never a session that only records the parent (one `start-work`, `start-review`, `new-session` or `create-manager` made from it), nor a child spawned before child notices existed. Pressing **Stop** on a parent in the web stops it at once and, when some of those children run their turn on the SDK runtime, asks "Also stop its N children?": **Stop all** stops their turns too (and leaves alone a turn the parent started since its Stop), **Only this one** (or Esc) leaves them running. `crow interrupt --session <uuid> --with-children` does the same from the CLI. Archiving a parent with live children archives it alone, and `crow set-status`'s answer asks about them in a `warning`; `crow set-status --session <uuid> archived --with-children` archives them too. Archiving a child never touches its parent.

### Second PRs

An agent told "one session, one PR" can still open a second PR by hand, or have one open on a branch it checked out. Crow catches it and asks (crow#1833). Nothing new is fetched: the PR-link pass already reads your open PRs on every board poll, and a second PR of a live work session is an open PR that:

- is not the session's own `pr` link, and no live session holds it as its `pr` link;
- is not from a fork;
- is tied to the session by at least one of: a primary `custom` link to it (the old workaround), its head branch checked out in one of the session's non-primary worktrees, or a `crow add-link --type pr` with its URL that Crow skipped because the session already has a PR.

A link Crow captured from the agent's output alone doesn't count, and neither does the branch of the session's primary worktree (that is its own PR's).

Crow never adopts it by itself. The web Inbox gets a **Second PR** card per PR, "PR #N in owner/repo isn't watched. Give it its own session?", with what tied it to the session and two buttons. **Spawn a child** runs [`crow spawn-child --pr`](cli-reference.md#crow-spawn-child) with the session as parent: the child checks the PR's branch out (taking over the parent's worktree when the branch is there) and owns the PR from then on, so the card goes. While the SDK runtime is off for work sessions, which a child needs, the card says so and links to the setting. The parent's agent didn't run that spawn and never reads its answer, so on a takeover crowd tells it itself: one line to stop editing, committing or pushing in that worktree. A running terminal agent gets it at once. An SDK agent gets it as a queued message: at once if it can take one, otherwise once it can (its runner back, its pending request answered, its usage limit over). An agent that isn't running, or a usage-limited terminal agent, isn't told. The dialog shows the answer's `warning` (the takeover, a child whose agent didn't start and how to start it) and which of the three it was: told, told once it can take a message, or not told, so tell it yourself. `crow spawn-child --parent <session> --pr <url>` run from a Manager or your own terminal does the same: the CLI asks crowd to tell the parent's agent, and the answer's `parent_notice` says which.

A second PR whose branch is checked out in the session's **primary** worktree (the agent switched branches there to open it) can't go to a child yet: a child can't take the worktree its parent's agent works in. **Spawn a child** is refused with what to do: switch that worktree back to the session's own branch, then spawn again, and the child gets a worktree of its own on the PR's branch. The `add-link` hint tells the agent the same. **Not separate work** records a dismissal on the session: that PR is never offered to it again. The same offers are `pr_offers` on `crow list-sessions` and `crow get-session` rows, and [`crow pr-offer list`](cli-reference.md#crow-pr-offer-list--crow-pr-offer-dismiss) / `crow pr-offer dismiss` are the CLI's view and its Not separate work. crowd.log has one `pr-offer:` line per new offer and per dismissal.

`crow add-link --type pr` with a second URL skips it and says why: `"reason": "session_has_pr"` and a `hint` naming `crow spawn-child --pr <url>`. Running it again with the session's own PR URL is the same quiet skip as before. The skills' contract says the same: one PR per session; another PR goes to a child with `spawn-child --pr`, never in as a `custom` link; and if `spawn-child` can't take it (the SDK runtime is off for work sessions, or it is a GitLab merge request, since `spawn-child` takes only GitHub PRs), the agent links it as `custom` and says so in its summary. A GitLab merge request's skip says that in its `hint`, and isn't recorded for an offer.

### New: one box that starts anything

**+** in the web sidebar opens **New** in the main pane (`#/new-session`): one box that takes a request in your own words, an issue link or a pull request link (crow#1834, crow#1988). It sits in the middle of the pane under a question, **What should we build in `<repo>`?**, and the repo's name there is the Repo picker. A line under the box says what Start will do, before you press it. Start fills in once there is something to start.

| In the box | Start makes |
|---|---|
| Text, with a repo | A session with no ticket, on a new branch of that repo, with the text as its first message |
| `/crow-cascade-epic <epic link>`, with any of its flags | The epic's [cascade session](#cascading-an-epic) |
| Text, or nothing, with **No repo** | A Manager in that workspace, with the text as its first message |
| An issue link (GitHub, GitLab or Jira), or a Jira key | A session on that ticket, as the board's **Start Working** does. When the repo isn't cloned here and one workspace claims it, the line says it will be cloned first |
| A pull request link (any of its tabs) by someone else | A [review](cli-reference.md#crow-start-review) |
| A pull request link of yours | **Work on it**: a session on its branch that owns the pull request. **Review** too, where the workspace [reviews your own](#reviewing-your-own-prs) |

Apart from the cascade command, only a text that is nothing but the link counts as one: "fix <link>" is a request that names it. crowd reads the link first ([`crow start-preview`](cli-reference.md#crow-start-preview)), so the line has the ticket's title and workspace. If a live session already has the link, the line says so and Start opens that session. When the link can't be read, or crowd can't tell whose pull request it is, the line says that, and you pick Review or Work on it yourself. A merge request link isn't taken, nor an issue link that is really a pull request: paste its `/pull/` link. A Jira key starts once crowd has found its address; when it can't, paste the ticket's link.

- **The pickers.** Text needs a workspace (the last one you started in, else `defaults.managerWorkspace`) and a repo cloned in it (the last one you started in there is preselected; [`crow workspace repos`](cli-reference.md#crow-workspace-repos) lists them), or **No repo**. A link needs neither, so they go while one is in the box. A picked repo stays picked: a failed listing leaves it as it is, and while listings no longer have it (moved, renamed, or its folder unreadable) the picker asks, however often you reopen New, until you pick one; if it comes back, it's selected again. A picked workspace that is removed or renamed is treated the same way. If the workspaces or a workspace's repos can't be loaded (crowd is restarting, say), the box says so and tries again once the page is connected to crowd again, and on its 20-second poll; **Try again** does it at once. It looks again the same way while there is no workspace or no repo to offer, so one added from Settings → Workspaces, or a repo cloned since, shows up (**Look again** checks the repos at once).
- **Files.** Drop files anywhere on the page, paste a screenshot into the box, or use the paperclip (the way to add one from a phone). Each is uploaded at once, up to 10 MB (500 MB for an MP4, WebM or MOV video), and shows as a chip with an × to remove it; Start waits for an upload to finish. A session with no ticket, and Work on it, get them with their first message: a PNG, JPEG, GIF or WebP as an image, anything else as a path the agent can open. A Manager gets their paths at the end of its first message. crowd copies them into the new session's artifacts folder, so images and videos show in its Artifacts strip. An issue link, a cascade and a review have no first message of yours, so the box asks you to remove the files or say what you want in words. The files are on this machine, so another machine can't take them, and Automatic keeps a Manager that has some here. A start that is refused, or put back from its row, keeps its files.
- **Dictation.** Press the microphone, talk, and press it again or Esc. The button turns red and counts the time while it listens, for up to five minutes. The words crowd hears show under the text while you talk, about a second behind you; the last few may still change. When you stop, the whole recording is transcribed once more, and those words go in at the caret, after any selected text and never over it, and Start waits for them. Leaving New stops it at once and keeps the words. One box listens at a time: dictating or recording in another stops the first. **Where the audio goes:** from your browser to the machine crowd runs on, which transcribes it with macOS's own speech model ([ADR 0052](adr/0052-dictation-is-transcribed-on-crowds-mac.md)). Crow sends it nowhere else and saves no audio. If transcribing fails, the page holds the recording so you can **Try again** or discard it. It uses your browser's language, whose model macOS may download first. crowd's machine needs macOS 26 and Apple silicon; elsewhere, or for a language macOS can't transcribe, there is no button. A browser gives the microphone only to a page on localhost or https, and over plain http the button says so. If you refused the microphone, allow it in the browser's settings for the site, or for Crow.app in System Settings → Privacy & Security → Microphone.
- **Record your screen.** The screen button beside the paperclip records a screen or window you pick, and your voice from the microphone (not the computer's own sound), for up to 10 minutes. A red-edged bar with the time, **Stop** and **Discard** shows on every page of Crow while it runs. It also stops when you stop sharing. Start waits for the recording, which then shows as a chip with its length: press it to play it, × to remove it. The button is hidden where the browser can't capture a screen: on phones, and on plain http to another machine. There, attach a video made with the device's own recorder.
- **What an agent gets from a video.** An agent can't watch one, so any MP4, WebM or MOV attached in New, recorded there or not, brings two things along: a transcript with times, whose words go in the first message, and up to 12 stills as images, each named with its time. The video itself goes as a path. crowd makes the transcript on the machine it runs on, with Apple's speech recognition, in the browser's language: the audio goes to no other service. It needs macOS 26, and macOS may download that language's model the first time. A WebM has no transcript. When a transcript or the stills can't be made, or take longer than five minutes after the video has uploaded, the box says why, and you can start without them.
- **Where recordings are kept.** On the machine crowd runs on, in `$TMPDIR/crow/artifacts/`: first in a folder for the draft, then also in the new session's own folder, with the transcript and stills beside the video. Crow doesn't delete them, not even when you remove the chip after it uploaded or delete the session. They last until macOS clears its temporary folder, which it does by itself for files left unused for some days. To remove one sooner, delete the file. **Discard**, or × while it records, uploads nothing.
- **The agent.** One button names what you picked (**Opus 5.6 High**, or the agent alone when its model is the default), and opens the same menu as a session's [model switcher](agent-runtime.md): the agents down the side (Claude, Codex, OpenCode, Grok and Antigravity), then the models with a search box and stars, the effort levels, and the permission mode under them. Here an agent's tab picks that agent and lists its models, since nothing is running to hand off; the sliders icon is the default agent. Ultracode isn't in it: that is a switch on a session that runs. Each browser remembers the agent, its model and effort, and a mode for each kind of session. A start waits until crowd has said what the agents take, if it has a remembered choice to send, so it never runs with other options than the ones you picked. Left at **Default**, a start uses the agent and mode set in Settings; a session with no ticket is Claude's. A model, an effort and a mode need the [SDK runtime](agent-runtime.md): for a start that would run in a terminal the menu says so in place of the lists. Another machine takes none of the three, so with one picked, a Host on **Automatic** keeps a Manager on this machine, and the note under Host says so. A review takes them once you name the agent. [`crow start-options`](cli-reference.md#crow-start-options) lists what each agent takes. A session with no ticket, and Work on it, run only on the SDK runtime, so while that is off for work sessions the box says so and links to Settings → Experimental.
- **A Manager in one step.** ⌥-click, right-click or a long press on **+** opens New with **No repo** picked. The board's **Cascade** opens New with `/crow-cascade-epic <epic link>` in the box, so you can add a flag before you start it: that makes a [cascade session](#cascading-an-epic), not a Manager.
- **Enter** (or **Start**, the paper plane) starts it and opens the session once it is up. **⌘/Ctrl+Enter** (or **Start & next**, the plane with a plus, or ⌘/Ctrl-click on Start) starts it in the background and leaves a fresh box with the same workspace and repo. In a session's own composer, ⌘/Ctrl+Enter still queues the message: the new binding is New's alone. On a phone's on-screen keyboard Enter is a newline, as in the session composer; tap Start.
- **A session with no ticket.** Start calls `spawn-child` with no parent and the prompt as its task: no ticket is fetched or made, and nothing is typed anywhere. The session is a [child session](#child-sessions) without a parent: a work session named `{repo}-{slug}` from the prompt, in its own worktree on `feature/{slug}`, running Claude Code, Codex, OpenCode, Grok Build or Antigravity on the SDK runtime. Its first message is the prompt as typed, then the one-PR rule. The rule says to start a child for a second PR. It completes when its PR merges, and not before its own live children finish if it started any; one that never opens a PR stays open.
- **In the sidebar.** The session shows at once under **Starting**, until its own row arrives: a new session named as crowd names this start's, `{repo}-{slug}` from the prompt (or with a `-2`, `-3` suffix). So two starts in one repo each keep their own row until their own session arrives.
- **When crowd refuses it** (the repo isn't cloned, the path is refused, the SDK runtime is off for work sessions), nothing was created: the box keeps the text, and Review or Work on it for a pull request, and shows crowd's message. An issue link's setup that fails partway says the step, and names the [Manager finishing it](#starting-from-a-ticket-link), with a link to it. A background start that is refused after you typed something new, or picked another workspace or repo, shows a **Couldn't start** row instead; click it to put the prompt back in the box. A row stays until the box holds that very start (its prompt, in its workspace and repo), you dismiss it, or the page reloads, so one prompt refused in several repos keeps a row for each.
- **When the answer is lost** (the page lost its connection to crowd, even because some other message was too large for it, or gave up waiting), the start may well have gone through: crowd finishes a spawn it began. So it isn't shown as refused. Its row stays under Starting, marked **Lost touch**, until its own session arrives or crowd answers late, and from Enter the prompt leaves the box, so Enter can't start it twice. Its own session is told by its name, `{repo}-{slug}` (the slug from the prompt's first four significant words, as crowd makes it). So while another start from the page shares that name and is still open, no session settles the lost one: it keeps its row, and its prompt, until the other is answered, and a lost start that made no session keeps them until you dismiss it. A session of that name started elsewhere (another tab, `crow spawn-child`, MCP) can't be told apart from its own, and does settle it. Click the row to put the prompt back; it asks first, since sending it again could make a second session.
- **A reload clears the box.** Its text, its files, a dictation under way and its Starting, Lost touch and Couldn't start rows live in the page, as Chat's drafts do; only the last workspace, repo and agent choices are kept. A start crowd already has still runs, and its session shows up in the sidebar like any other. A refusal that comes after the reload isn't shown, and its prompt is gone: crowd logs it in `~/Library/Logs/crow/crowd-automation.log` as `spawn-child: refused (<code>): …`.

Spawns in one clone fetch origin one at a time, since two overlapping `git fetch` runs fail when origin has moved; a fetch that meets a ref lock held by a git outside crowd is tried once more. Each fetch has 90 seconds, in every `spawn-child` (children, MCP and dispatch too): one stuck on a dead connection is stopped then, its spawn is refused saying so, and the next spawn in that clone goes ahead. A healthy fetch that needs longer, in a clone far behind origin, is stopped too, and a killed fetch keeps nothing, so the refusal names the `git fetch` to run in that clone yourself before you try again.

## The sidebar's four sections

Every session is in one of four places, and the web sidebar has a heading for each and no others ([crow#1987](https://github.com/corveil/crow/issues/1987), [ADR 0049](adr/0049-four-session-states.md)):

| Heading | What is under it |
|---|---|
| **Needs you** | Something waits on you: see the table below. |
| **Working** | Every other open session. The ones whose agent is running come first, then the idle ones, newest first. **An idle session with nothing for you to do is here.** |
| **Later** | Set aside: [snoozed](#snooze) by you, or idle for a week. Soonest wake first. |
| **Done** | Completed and archived, unless one still needs you: a review that failed, or a release that others wait for. |

crowd decides what a session needs you for, once, and `crow list-sessions` carries it on each row: `state` (`needs_you`, `working`, `later` or `done`) and `needs_you`, a list of `{kind, message, since}`, most urgent first. The heading, the [Inbox](agent-runtime.md#the-inbox), the CLI, MCP and the snooze rules all read that one answer, so the number beside **Needs you** is the number on the Inbox.

| `kind` | It needs you because |
|---|---|
| `question`, `approval`, `plan` | The agent asked, waits for an approval, or has a plan for you. |
| `attention` | A terminal agent raised something else, such as a lost state bridge. A notice that it is only at its prompt doesn't count. |
| `run_failed` | Its last run or turn failed. A usage limit isn't one: it ends by itself, so the session stays under Working with its red pill. |
| `agent_exited` | The agent isn't running. |
| `review_failed` | A review ended with no verdict. Finish it, reopen it, or start a newer review of the PR. |
| `merge_ask` | Its PR is approved and its [merge setting](#the-merge-setting) is Ask me. |
| `merge_blocked`, `rebase_stuck` | Crow couldn't merge the PR, or rebase its branch, after several tries. While it is still on those tries, the session isn't here. A stuck rebase stays here even where Crow keeps trying about every 15 minutes, as with a worktree that has uncommitted changes. |
| `review_stopped` | Crow [stopped prompting](#at-most-two-prompts-per-review-crow1919) about a change request. |
| `second_pr` | It opened a [second PR](#second-prs) no session watches. |
| `release` | The [release](releases.md) it works on waits on you. One that [other releases wait for](releases.md#one-release-at-a-time) counts when its session is finished too, and is the primary Manager's when that session is deleted. |

The Inbox also has items that are no session: a dispatch run waiting for approval, an [AWS sign-in](#aws-sign-ins), a failing job, a merge number that jumped, a release record that can't be read. Each has a row under **Needs you** too, so the counts agree.

- **In review is a line, not a place.** An In Review session's row has a line about its PR (`PR #12 in review`, `approved`, `changes requested`, `merged`), and sits wherever its state puts it. Job runs and reviews have an icon by their name.
- **Families move as one.** A session and the ones [nested](#nested-sessions) under it are under **Needs you** if any of them needs you. The primary Manager has its button at the top and gets a row only when it needs you. Extra Managers stay above the headings, in the order you dragged them into, until they or a child of theirs need you. One that an open session started is in that session's family instead.
- **No bouncing.** crowd holds an SDK session at `working` for 2 s after a run ends, so a queued next run doesn't move the row down and up. A terminal session gets the same 2 s in the browser. Neither is held when it now needs you.
- **Folding.** Click a heading to fold it to its name and count. Later starts folded, and each browser remembers the ones you fold. A folded Needs you shows its most urgent row's pill, and a folded Working shows a usage limit's.
- **The pills.** A row says what its agent does, whatever its PR is up to:

  | Pill | Means |
  |---|---|
  | **Needs you** | An approval or a question waits. The tooltip says which. |
  | **Plan ready** | The agent's plan waits for your approval (an `ExitPlanMode` request, or Grok Build's `exit_plan_mode`; SDK sessions). |
  | **Failed** | The last run failed. |
  | **Unread** | The latest run finished since you last opened the session (SDK sessions). |
  | **Working** | A turn is running, with its time so far, or its subagents still are. |

  Terminal rows get **Needs you** from a permission prompt or question, and **Working** from their hooks, timed from the last prompt. Their other states (Finished, Waiting, Agent exited, the usage limit) show as a badge. **Merge blocked**, **Rebase stuck**, **Second PR** and **Release needs you** are badges too.
- **Finishing and setting aside.** The header and the row's menu have the same two actions: **Finish** moves the session to Done, and asks whether to close its issue too when it has an open one; **Snooze…** moves it to Later. **Reopen** and **Unsnooze** undo them. **Delete** is for a finished session, so finish an open one first. **Rename** is in the menu, so it works on a phone.
- **Copying a session's ID.** Right-click its row (on a phone, long-press it or tap its ⋯) and pick **Copy session ID**. It is the UUID that `crow` commands take as `--session`.

## Nested sessions

The web sidebar draws a session indented under the one that started it, and nowhere else (crow#1984). It reads `parent_session_id`, which every session an agent starts gets ([session lineage](cli-reference.md#session-lineage)).

- **Managers nest too.** A Manager that a session started, with `crow create-manager` for example, is under that session, and so are the sessions the Manager starts (crow#2032). A Manager that an extra Manager started nests under that one. A nested Manager can't be dragged. One you opened, or the primary Manager started, stays at the top, where you can.
- **A family outlives the sessions in the middle of it.** A finished session is under Done, but what it started stays with the open session above it. When a session is deleted, by you or by [automatic cleanup](cli-reference.md#crow-cleanup-get--set), crowd notes on each session right below it the nearest one above that still exists (`family_parent_id` in `crow list-sessions`). Only the nesting reads that: [child notices](#child-notices), the cap on children, **Waiting on N** and completion go by the parent alone. A link that a deletion broke before crowd kept this can't be restored.
- **Where a family sits.** Under **Needs you** if any of it needs you, else under **Working**, or by an extra Manager's row at the top. The ones that need you come first under the parent. A child's own children sit in the same family, one level deep.
- **Folding.** The line under the parent counts its sessions. Click it to fold them. Folded, it shows the most urgent session's status: an approval or a plan, then a question, then Working, then an exited agent, a usage limit, a failed run, a parent waiting on its children and an unread finish. The session you have open stays visible under it. Each browser remembers which lines are folded.
- **What doesn't nest.** The primary Manager is no one's parent here: most work starts there. Open sessions nest only under an open parent, finished ones only under a finished one, and snoozed ones only under a snoozed one, so a session is never hidden in a section that isn't its own. A session with none of those above it is its own row: when the session at the top of a family is finished, snoozed or deleted, what it started moves out.

## Snooze

Snoozing is the one way to set a session aside: until a time, or until it needs you. It moves to **Later**, and wakes early only when it needs you (crow#1828, crow#1987). A session an earlier Crow had **paused** is snoozed with no end time, and `crow set-status <uuid> paused` still works and does the same.

- **Snoozing.** Pick **Snooze…** in a session's menu (right-click the row, or its ⋯), or run [`crow snooze-session`](cli-reference.md#snooze-crow-snooze-session-crow-unsnooze-session). The dialog's presets are worked out in your browser's time zone and sent to crowd in UTC: in 1 hour, in 3 hours, this evening at 18:00 (tomorrow's once it is past 18:00), tomorrow at 9:00, Monday at 9:00 (a week out on a Monday), until it needs you (no end time), or a date and time you pick. Any open session can be snoozed, extra Managers and job runs included, except the primary Manager. A session that is completed or archived while snoozed leaves its snooze, with no wake. While its agent waits on an approval, a snooze is refused, because it would block the agent out of sight. With a question open, it is allowed: the question stays open and doesn't wake it.
- **While it sleeps.** It is under **Later**, folded until you open it. Each row says when it wakes, and its tooltip says what else wakes it. An SDK session's runner parks as soon as nothing holds it ([parked sessions](agent-runtime.md)), with no 10-minute idle wait. Snoozing the session you have open takes you home, so its view lets go of the runner. The session keeps working: Crow's own prompts, such as a failing check or a change request, still reach its agent, starting a parked runner, and they don't end the snooze.
- **With no end time, it is held too.** Crow then starts no work in it by itself, as it didn't in a paused session: it doesn't ask the agent to continue a turn that a runner's exit [cut short](agent-runtime.md), it doesn't send a job run's remaining prompts or complete the run, and its PR isn't on the [CI queue](ci-queue-controller.md). A held job goes on when the snooze ends, also after a `crowd` restart, and its 12-hour limit counts from then. If you finish it instead, its remaining prompts aren't sent. A turn that is already running isn't stopped, Crow's prompts about a failing check or a change request still arrive, and a PR set to Ship still merges, by the auto-merge watcher or, where it acts, the [merge train](merge-train.md). A snooze until a time holds nothing, and neither does the move to Later after a week idle.
- **Waking.** crowd checks every snoozed session every 30 s, with or without a browser open. The snooze ends at its time, or earlier on the first of these that happens **after** it was snoozed:

  | Wakes it | |
  |---|---|
  | Its time comes | `timer` |
  | The agent asks for an approval | `approval` |
  | The agent asks a question | `question` |
  | A run fails | `failed_run` |
  | You send it a message (the web composer, or `crow send` from outside a Crow session) | `operator_message` |
  | The agent stops running, or a terminal agent raises something else | `agent_exited`, `attention` |
  | Its approved PR waits for Ship or Hold | `merge_ask` |
  | Crow gives up merging its PR or rebasing its branch, or stops prompting about its review | `merge_blocked`, `rebase_stuck`, `review_stopped` |
  | It opens a second PR, or another one | `second_pr` |
  | Its release starts to wait on you, or for something else than before | `release` |
  | With `--wake-on review` (or the dialog's box): a reviewer requests changes, or its self-review asks for changes | `review` |
  | With `--wake-on checks`: a check on its PR newly fails | `checks` |
  | With `--wake-on closed`: its PR is merged or closed | `closed` |

  A finished run never wakes it, and neither does a message from another session, an MCP client or Crow itself. A message you queue counts when you queue it, so one you queued before snoozing doesn't wake it when the queue sends it. A terminal session wakes for a permission prompt or question newer than the snooze. A notice that the agent is at its prompt, such as Grok's, doesn't. What was already so when you snoozed it wakes nothing: a check that was failing, a closed PR, a blocked merge, an agent that had exited. If that clears and comes back, it does, and so does another of the same kind: a release that was slow and has now failed, or a merge blocked for another reason. The same reason at a later commit doesn't. For the first 5 minutes after crowd starts, while it reads PRs and agents come back, none of these last few is compared. Some take longer to find again after a restart: a rebase that was stuck takes about 15 minutes, and any PR takes as long as GitHub is out of reach. Until Crow has looked, it counts as still so and wakes nothing.
- **After a week idle.** A session idle for 7 days moves to Later by itself, with no end time. Idle means open, with nothing running, queued or waiting on you, and no live child. The week counts from the last thing that happened to it: its agent's last turn, a change to it, you opening it or having it open on screen, or its last snooze ending. Crow only started recording when you open a terminal session with this version, so after the upgrade each one gets a whole week first. It comes back like any snoozed session, and also when its agent works again, however short the turn. The primary Manager never moves. Its row says **Idle for a week**, and `snoozed_for_idle` is true. Turn it off in Settings → General (**Move idle sessions to Later**), or with `crow ui set --move-idle-to-later false`; sessions already moved stay there until you unsnooze them.
- **After it wakes.** It goes back to **Needs you** or **Working** with a **Woke** pill, which stays until you open the session. Waking doesn't start a parked runner. `get-session`, `list-sessions` and MCP `list_sessions` carry `snoozed_until`, `snoozed_at`, `snooze_wake_on`, `last_snooze_wake_at`, `last_snooze_wake_reason`, `snooze_woke` and `snoozed_for_idle`. **Unsnooze** in the menu, or `crow unsnooze-session`, ends a snooze as your own choice, which is not a wake: it shows no Woke pill.

Each snooze, wake and unsnooze is one `[Snooze]` line in crowd's log. A wake line names its reason, and a snooze line made within 10 minutes of a wake is marked as a noise wake.

## AWS sign-ins

A session that needs AWS can wait for you to sign in without asking you to type that you did (crow#2014). The `crow-release` skill does this. Any session can, with [`crow aws wait`](cli-reference.md#aws-sign-ins-crow-aws).

- **Add each profile once.** Settings → Integrations → AWS takes a profile name from your AWS config and the 12-digit account it should reach. Until you add one, Crow runs no AWS command for it; a session can still wait on it, and the Inbox says what is missing. Profiles are added and removed only in the web UI, in a browser on the machine that runs `crowd`. The `crow` CLI can't do it, so an agent can't by mistake. An agent that runs as you and sets out to imitate the web UI still could.
- **The Inbox card** names the sessions that wait and their steps. **Sign in on this Mac** shows only in a local browser and lets the AWS CLI open the browser window. **Sign in from my phone** shows a link and a code that work on any device. Both run `aws sso login`, for up to 10 minutes; the link and code show only on the page that started the sign-in. Signing in from your own terminal works just as well. A session that works on a release has the same buttons on its [release card](releases.md#the-release-card).
- **When it is signed in**, each waiting session gets one message naming the steps it can now run. A busy session gets it after its turn, and a sign-in that ended meanwhile sends nothing. If the profile reaches another account, no session is told to go on and the card says which account it found.
- **What Crow asks, and when.** `aws sts get-caller-identity --profile <name>`, of which it keeps the account number and whether it worked. It asks only while a session waits (when a modified time in `~/.aws/sso/cache` changes, and once a minute) and when a session asks. It opens no file under `~/.aws`, and what the CLI printed, the link and the code are never logged.
- **A wait** survives a `crowd` restart. It ends when the session is told, withdraws it (`crow aws cancel-wait`), or is completed, archived or deleted.

The device sign-in needs AWS CLI 2.22 or newer. Each change of state is one `[aws-sign-in]` line in crowd's log.

## Catch up

Crow completes a work session only on positive evidence that it is finished ([Lifecycle](#lifecycle)): its ticket closed, with its PR, if any, merged or closed; or, with no ticket, its PR merged or closed. A session whose problem someone else fixed on main, or whose work a teammate's PR overtook, sees none of that, so it stays in the sidebar until you read it end to end. So does one whose PR merged or closed while its ticket stays open, which Crow keeps open on purpose: the ticket may have work left. The bundled `crow-catch-up` skill does that reading (crow#1829). It is installed in every dev root, works by name in any session, and is ported from tstack's `catch-up` skill.

- **What it checks.** Against freshly fetched `origin` and live GitHub: whether the session's PR merged or closed, whether the problem is still on its base (it cites the commit that removed it), whether a teammate's merged PR or further-along open PR covers it (it cites the PR), and whether its ticket was closed. It proposes **DROP** only on clear evidence. A borderline call is **CONTINUE**. While the ticket is open, a merged or closed PR is not enough for a DROP: the skill checks the ticket against what landed, and anything left, or unclear, is CONTINUE. `--stale`, which reads states and not code, proposes CONTINUE for every session whose ticket is open, unless a teammate's open PR on that ticket is further along.
- **DROP asks first.** It lists the exact actions and asks once. Close the session's own PR, only if you (the `gh` viewer) authored it. Close its ticket, only if you opened it, only on evidence that the ticket's own work is done or no longer wanted (never because the session's PR merged or closed), and not when a teammate's open PR will close it. Comment on that teammate's open PR, ending with the Crow footer. Then snooze the session with no end time (`crow snooze-session --indefinitely`), last, and only if every earlier step succeeded. Nothing is written before your yes, and it never merges anything. A session Crow already completed because its ticket and PR closed needs no [snooze](#snooze).
- **CONTINUE summarizes.** Under 100 words: what this is, where it's at, what's left, and the next step. When the branch is behind its base it says by how many commits and names its own PR mode (`/crow-catch-up <pr-url>`, [above](#old-prs-go-to-crow-catch-up-crow1811)). It doesn't rebase or push.
- **From a Manager.** `/crow-catch-up --session <uuid>` reads another session through `crow get-session`, `crow list-links`, `crow list-worktrees`, `git -C` and `gh`, and sends nothing into it, so a large idle session isn't made to re-read its context and a stopped runner isn't started. `/crow-catch-up --stale [days]` (default 3) lists every active work session, snoozed ones included, whose last model call (`context.last_request_at`) is that old, one line each with a proposed verdict and an evidence link, and marks the ones already snoozed. It writes nothing.

A DROP always asks first. The skill's report starts with `DROP:` or `CONTINUE:`, and a declined DROP ends with `DROP declined: nothing changed.`

## Automation notifications

Every automation above acts without you asking, so each one announces itself. Alongside the
five agent/PR events (Task Complete, Agent Waiting, Review Requested, Changes Requested, CI
Failing), the daemon pushes seven **automation** events to connected clients at the moment a
watcher acts:

| Event                    | Fires when                                                              |
| ------------------------ | ----------------------------------------------------------------------- |
| Auto-Workspace Created   | A [start from a ticket link](#starting-from-a-ticket-link) created its session (named in the title) or failed (`Workspace setup failed`, naming the fallback Manager when one opened) |
| PR Merged by Crow        | Crow merged a PR set to Ship                     |
| Auto-Merge Blocked       | Crow gave up on a PR set to Ship (needs attention — a permanent skip latches, so nothing re-announces it) |
| Branch Rebased           | An auto-rebase (or merge) succeeded and pushed                              |
| Rebase Conflicts         | An auto-rebase hit conflicts (needs attention — deliberately harsher tone) |
| Rebase Stuck             | An auto-rebase can't proceed — a dirty worktree (Crow's own `.claude/settings.local.json` edits don't count, CROW-1785), or local commits a force-push would destroy (needs attention; fires once per PR + reason) |
| CI Queue Needs You       | The experimental [CI queue controller](ci-queue-controller.md) needs a decision: a holder lost `ci:full`, a failure got no fix, a session PR is on Ask me, a green PR won't merge, or it stripped a PR you may have labeled by hand. Answer it on the [Merge train page](merge-train.md#where-it-shows) |
| Config Reloaded          | `{devRoot}/.claude/config.json` changed and was picked up               |

Each has its own **Enabled / Play sound / System notification / Sound** row under
**Settings → Notifications**, on top of the global mute and sound/system category toggles.
Unlike the session events, these are not suppressed when you are already looking at the
session they belong to — an action Crow took on your behalf is worth surfacing either way.

Transport is the existing `/rpc` WebSocket: the daemon broadcasts an idless JSON-RPC
`notify` frame (`EventHub.notifyFrame`), which the web client turns into a chime plus a
browser/Tauri notification with the same 2s per-`(key, event)` dedup as everything else.

## Per-PR feature notes

Short descriptions of each shipped automation, in roughly the order they fire during the lifecycle.

### #211 — Auto-create workspace on `crow:auto` / `crow:explore` label

When an issue assigned to you carries the `crow:auto` label *and* the **Auto-launch workspaces** toggle is on (PR #312, off by default), the issue tracker auto-creates a workspace for it on the next polling cycle (every 60s). It picks the right repo, opens a worktree, captures ticket metadata, and launches Claude Code in plan mode with the issue context. A `crow:explore` label on the same watcher bootstraps an exploration session instead (CROW-1149): same worktree/session, read/explain seed prompt, no In Progress board move and no PR. If both labels are present, `crow:auto` wins and both are stripped. Issues in `excludeTicketRepos` are skipped. While the toggle is off the labels are left in place, so flipping it on later still picks up previously-labeled issues.

crowd sets the session up itself, with no Manager: see [Starting from a ticket link](#starting-from-a-ticket-link).

### #189 — Manager auto permission mode

The Manager terminal launches in `--permission-mode auto` by default so orchestration commands run without per-call prompts. On Claude Code 2.1.257–2.1.338 a one-time extra-workdir Read prompt could stall the pane (CROW-1176); 2.1.339 removed it (#1673). `--permission-prompts none` does not apply to that TUI (CROW-1215). Toggle is at **Settings → Automation → Manager Terminal**. See above for plan / model requirements.

### #182 — Positive-evidence auto-complete

Auto-complete (PR merged / issue closed) no longer fires solely because the ticket dropped out of the open-issue list. Work sessions need a MERGED/CLOSED PR record in the payload, or the ticket URL in the recently-closed set. A Claude Code terminal is **not** required (`decideSessionCompletions` does not look at one). The ticket may be `session.ticketURL` (`set-ticket`) or a `.ticket` add-link row (CROW-1244) — the two stores are the same product concept. A work or job session with no ticket completes on its `.pr` link alone, on the same MERGED/CLOSED record and only when the cycle's PR data is complete (#1815). The floor guard, which skips a cycle whose open-issue list is empty while ticketed sessions exist (a likely partial fetch), holds back only ticketed sessions, and PR-only sessions don't count toward it. Review sessions complete on a `.pr` link alone, under their own rules.

### #213 — Auto-suggest opening a PR

When a session completes its work locally but no PR is linked, Crow surfaces a "Open PR" suggestion on the session detail surface. Clicking it walks Claude Code through `gh pr create` against the session's branch.

### #209 — Auto-start review sessions for opted-in repos

A per-workspace setting (Workspaces → edit workspace → Auto-review). When on, any reviewable PR in that workspace's repos triggers a review session in the background — Crow clones into `{devRoot}/crow-reviews/`, launches Claude Code with the review prompt, and surfaces it on the review board when ready.

If a workspace folder already holds a clone of the repo, the review's clone takes the commits and files from it that are also on GitHub, and downloads only the rest. The review is still of the PR's head on GitHub, and your clone is only read: unpushed commits, stashes, config and hooks stay out of the review's clone, which works without yours from then on. Crow downloads everything, as it does with no local clone, when yours is shallow, partial, small or mostly unpacked (`git gc` fixes that), or when taking from it fails.

The clone is made in a hidden `.cloning-…` folder in `crow-reviews/` and moved to its place when it is complete. One that a crash left behind is removed by the first new review clone made a day or more later.

### #214 — Auto-respond to PR status changes

See the **Auto-respond** toggles in the Settings tab section above. Crow watches the PR for review-changed and check-failed transitions on the standard 60-second polling cycle.

### #299 — Auto-merge on `crow:merge` label

> The history of the feature. Since crow#1977 Crow never arms GitHub auto-merge: see [Auto-merge](#auto-merge) and [the merge setting](#the-merge-setting).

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
| The merge setting and its label | `Packages/CrowCore/Sources/CrowCore/Models/SessionAutonomy.swift`, `Packages/CrowEngine/Sources/CrowEngine/AutoMergeController+MergeSetting.swift`, `IssueTracker+Autonomy.swift` |
| Auto-merge watcher (Ship)| `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift` (`applyAutoMerge`, `extractCrowSessionUUIDs`, `crowAuthored`) |
| Auto re-request review            | `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift` (`applyAutoReRequestReview`, `autoReReviewSkipReason`, `agentSettled`) + `AutoReReviewController.reRequestTrigger` + `PRStatus.changesRequestedState` + `MergeGate.evaluate` + `CodeBackend.requestReviewers` |
| Auto-merge verdict → UI          | `Packages/CrowEngine/Sources/CrowEngine/IssueTracker.swift` (`AutoMergeSkipReason.state`, `publishAutoMergeVerdict`) → `Packages/CrowDaemon/Sources/CrowDaemon/SnapshotRPCHandlers.swift` (`list-sessions-live` → `auto_merge_state`) → `.../web/pr-glyphs.js` (`PR_AUTOMERGE_GLYPH`, `prAutoMergeGlyph`) |
| Merging a Ship PR                | `Packages/CrowEngine/Sources/CrowEngine/MergeGate.swift` (the gate), `AutoMergeController.swift` (`evaluateAutoMerge`), `AutoMergeController+Attempts.swift` (`attemptDirectMerge`) + `CodeBackend.merge`; per-repo opt-in `WorkspaceInfo.mergeWithoutReviewRepos` |
| Automation notification push     | `Packages/CrowDaemon/Sources/CrowDaemon/CrowDaemon.swift` (`wireTrackerAutomations`) + `EventHub.notifyFrame`             |
| Notification events + defaults   | `Packages/CrowCore/Sources/CrowCore/Models/NotificationEvent.swift`                                                       |
| Snooze (crow#1828)               | `Packages/CrowCore/Sources/CrowCore/Models/SessionSnooze.swift` (the rules) + `Packages/CrowEngine/Sources/CrowEngine/SessionSnoozeController.swift` (the 30 s check) + `Packages/CrowDaemon/Sources/CrowDaemon/SnoozeRPCHandlers.swift` + `.../web/session-snooze.js` |
| AWS sign-ins (crow#2014)         | `Packages/CrowCore/Sources/CrowCore/Agent/AWSSignIn.swift` (the rules) + `Packages/CrowDaemon/Sources/CrowDaemon/AWSSignInService.swift` (asking, waits, sign-ins) + `AWSSignInRPCHandlers.swift` + `.../web/inbox.js` (the card) |
| Nested sessions (crow#1984)      | `.../web/session-nesting.js` (`nestedRoots`, `nestedByRoot`) + `.../web/sidebar.js` (`groupSessions`) |
| Catch up (crow#1829)             | `skills/crow-catch-up/SKILL.md` (the skill, twinned in `Resources/`, installed by `Scaffolder` for Managers and, in the session plugin, for every other session: [ADR 0044](adr/0044-session-skills-plugin.md)) |
| Chime / browser notification     | `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/notifications.js` (`onServerNotify`, `emitEvent`)                             |

## See also

- [Configuration](configuration.md) — full schema for `{devRoot}/.claude/config.json`, including `excludeReviewRepos`, `excludeTicketRepos`, `remoteControlEnabled`, and `managerAutoPermissionMode`.
- [Getting Started](getting-started.md) — first-launch setup that creates the config file these toggles write to.
- [Troubleshooting](troubleshooting.md) — what to do when an automation does not fire as expected.
