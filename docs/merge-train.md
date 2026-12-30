# The merge train

One train per repo decides, for every PR you set to **Ship**, when its branch is updated, when it gets `ci:full`, and when it merges ([ADR 0047](adr/0047-one-merge-train-per-repo.md), crow#1978).

You choose per repo whether it **acts** or **only plans**. No repo acts until you say so.

## Letting it act in a repo

```bash
crow merge-train set --repo acme/api --acting true     # it updates, labels and merges
crow merge-train set --repo acme/api --acting false    # back to at most planning
```

or the **Let it act** and **Only plan** buttons beside the repo on the Merge train page. It takes effect at once, without a restart, and is stored as `mergeTrain.actingRepos` in `config.json`.

While it acts in a repo (crow#1983):

- **Nothing else in `crowd` updates a branch for being behind, adds or removes `ci:full`, or merges there.** The auto-merge watcher and the CI queue leave the repo alone. Auto-rebase still fixes conflicts, which change content, and nothing else. An agent can still push, label or merge by itself; its instructions tell it not to.
- **It merges whether or not the auto-merge watcher is on.** Letting it act is the switch.
- **Merge PR** sets the PR to Ship and puts it at the front ([below](#merge-pr)).
- `merge.trainShadow` makes no difference there.

Turned back, the auto-merge watcher, auto-rebase and the CI queue take over on their next poll. A merge or update already sent to GitHub isn't called off.

## Only planning (trial)

```bash
crow flag on merge.trainShadow --days 14
```

or Settings → Experimental → Trials. In every repo where it doesn't act, it then writes down each step it would take beside what happened to the PR, and changes nothing on GitHub. `crowd` looks within a minute, and then every minute. `crow flag off merge.trainShadow` stops it; the log stays.

## Who adds `ci:full`

In a repo with the CI Gate convention the full suite runs only once a PR has `ci:full`. The review skill used to add it on approval. It no longer does (crow#1983), so:

| The PR | Who adds it |
|---|---|
| On Ship, where the train acts | The train, on the PR's turn |
| On Ship, where it doesn't, with the [CI queue](ci-queue-controller.md) on and the PR one it takes: of an `active` or `inReview` work session that isn't [snoozed with no end time](automation.md#snooze), on that session's branch | The CI queue, one PR at a time. Not while you hold the PR in the queue or have stopped the queue for its repo: release it, start the queue, or add the label yourself |
| Any other on Ship, where it doesn't | The auto-merge watcher, once the PR's review passes and only its suite is missing. PRs approved together all run at once. Needs **Merge PRs set to Ship** in Settings → Automation |
| On Ask me | You: choose **Ship**, or add the label on GitHub |
| On Hold | Nobody, and Crow takes it off |
| Of no session on this Crow (a person's, Dependabot's), or without a `Crow-Session` trailer | A person: add the label on GitHub, or run `gh pr edit <url> --add-label ci:full`. The train leaves that label on |

## Who is on it, and in what order

The open PRs set to Ship ([the merge setting](automation.md#the-merge-setting)). Approved ones come first, then the oldest. PRs on Ask me or Hold aren't on it.

- **Where it acts**, these are the PRs the auto-merge watcher would merge: of any work or job session, or of a Manager, also a finished one or one [snoozed with no end time](automation.md#snooze), and only with a commit that carries the `Crow-Session` trailer of a session here. The train doesn't update or merge a PR without one, or add or remove its `ci:full`, unless you press **Merge PR** on it.
- **Where it only plans**, those of `active` and `inReview` work sessions, each on its session's branch, and not of one snoozed with no end time.

Where the base branch requires up-to-date branches, one PR has the **turn**, and only it is updated and tested. It goes to a PR that can merge as it is, then to one whose suite has passed or is running on its current commit, then to the first in order. Where the base doesn't require that, there are no turns: nothing is updated, and each PR goes as soon as it can. A rule that can't be read counts as required.

While one PR has the turn, the train takes `ci:full` off any other PR on it whose suite is waiting or running, also when you added the label. **Merge PR** is the way to put a PR first.

## States

| State | Meaning |
|---|---|
| `queued` | It waits for a person, its agent or GitHub: a draft, or no approval yet |
| `ready` | Only the PRs ahead of it keep it from going |
| `updating` | Its turn: its branch is due an update, or its new commit's first run hasn't started |
| `testing` | Its full suite is due or running |
| `merging` | The [merge gate](automation.md#the-merge-gate) passes |
| `merged` | Merged in the last 24 hours |
| `needs_you` | `conflict`, `red_checks` or `stale_approval`. Its agent fixes the first two; the third needs another review |

- A PR that needs a new commit gives up its turn at once. One that waits on something else keeps it for 10 minutes, or for 30 once its suite has passed on an up-to-date commit. Either happens only when another PR could go.
- When GitHub says `UNKNOWN`, the PR keeps its state and nothing is planned. A suite that is already running because of the train still counts.
- When a PR merges outside the train while another is being tested, the tested one is behind and is updated at once. Its label stays on.
- Before it starts a suite, the train waits up to 45 minutes for a suite running on a PR that isn't on it: another person's, one of yours on Ask me, or one without a `Crow-Session` trailer. It doesn't wait for one on Hold, which won't merge.
- In a repo without the CI Gate convention no `ci:full` is planned, and `testing` means the PR's ordinary checks are running.
- While it only plans, a step nobody else takes for 30 minutes passes the turn on, so that one PR doesn't hide the plan for the rest. A PR that gave up its turn gets it back only when something about it changes, such as a new approval, a PR leaves the train, the base moves on, or the PR holding the turn needs a new step. With nobody acting, the plan goes quiet.

## Merge PR

Where the train acts, **Merge PR** (and `crow quick-action --action mergePR`) sets the PR to Ship and puts it at the front, instead of merging at once. It answers `on_train`. The button is also there before the checks are green, because running them is the train's job.

- It goes after a PR whose suite has passed or is running, since that one is paid for.
- A PR that is closed, a draft, conflicting, or changed since you looked is refused, with the reason. So is one without an approval of its newest commit, because the merge happens later with nobody watching. The train checks that again right before it merges, so a commit pushed after the click needs its own approval. It makes no difference whether you press it on a work session or a review session.
- A repo that [merges without a review](automation.md#auto-merge) needs what its lists ask for instead, but only for a PR with a `Crow-Session` trailer of a session here. Another person's PR needs the approval there too.
- Setting the PR to Ask me or Hold, or turning the train off in the repo, forgets the click.

## When a step fails

- **For a reason that passes by itself** (GitHub or the network is down, the rate limit, GitHub says the PR isn't mergeable or its base just moved), the train tries again a minute later, for as long as it takes, and reads the PR and the gate again each time.
- **For any other reason** it tries three times, a minute apart. Then it goes on without the PR, says so on the session's ⛙ chip, and tries again within an hour. `crow retry-auto-merge --session <uuid>` tries at once, and so does a new commit.

The auto-merge watcher follows the same rule where no train acts, with two differences: it tries on each board poll, which is once a minute and also whenever you refresh the board, and after three tries it waits for you.

## Where it shows

- **The Merge train page** (`#/merge-train`, a sidebar pill while the train acts somewhere, or the trial or the CI queue is on): each PR's place, state and reason, what merged today, and the comparison below. A repo stays there for a week after its last PR merged. While the [CI queue](ci-queue-controller.md) is on, its queue and buttons are there too.
- **The CI chip on a session**, with the `ci.fullChip` trial on: `Train 2 of 5 · ready`, or beside the label, `ci:full · running · train 1 of 5`. The tooltip says why it waits, and a click opens the page. While the CI queue is on and the train doesn't act in the repo, the chip shows the queue's place instead, because the queue is what adds the label.
- **The ⛙ chip** on a Ship PR gives its place and why it waits, where the train acts.
- `crow merge-train status [--repo owner/name]`.

## Comparing the plan with what happened

For a repo where it only plans. Where it acts, the plan is what happens, and [`crow get-merge-numbers`](merge-numbers.md) has the suites and updates per merged PR.

```bash
crow merge-train compare --repo acme/api --days 7
crow merge-train compare | jq '.repos[] | {repo, planned, happened}'
```

Per repo it gives the full suites per merged PR, planned and happened, and per PR both lists of events and an `outcome`:

| Outcome | Meaning |
|---|---|
| `merged_as_planned` | It merged on the commit the train had planned to merge |
| `merged_before_the_plan` | It merged on a commit the train had tested or was testing, before it planned the merge |
| `merged_out_of_turn` | It merged before the train got to it, or to its last commit. Not in the suites per PR |
| `open`, `closed`, `left` | Not merged. `left`: its setting changed or its session ended |

- `planned.merges_refused` counts merges the gate stopped on the read right before. No planned merge is ever one the gate refused at that moment.
- A suite that passed before the PR got its turn counts as planned once the train plans the merge, because the train would have had to run it. So does each one that runs on a new commit while `ci:full` is on because of the train, even if the PR is waiting for another review. A run that skipped its jobs isn't a suite, and each run and each planned commit counts once, also when a PR leaves the train and comes back.
- `forced_suites` are suites the plan needed only because another PR merged into the same base out of turn. They aren't in `planned.suites_per_pr`.
- What happened is read once a minute, so a suite that started and was replaced within one is missed. [`crow get-merge-numbers`](merge-numbers.md) has the exact counts.

## Files

Beside crowd's `store.json`: `merge-train-log.jsonl`, both sides of the comparison for 14 days, and `merge-train.json`, whose turn it is and what was last seen. A restart of `crowd` goes on from there: the PR with the turn keeps it, and its suite. Delete them and the train starts afresh. Each step also goes to `crowd-automation.log` with a `merge-train:` prefix.

## Limits

- github.com only, as for the CI queue.
- One train per person: two Crows on one repo have two, and each sees only its own PRs. A train waits for the other's running suite before it starts one.
- It reads each Ship PR once a minute, and every 15 seconds while it has a step to take. Waiting to try a failed step again doesn't count. Where it only plans, it skips a minute when fewer than 1,000 GitHub GraphQL points are left.
- A step already sent when you turn it off, or change a PR's setting, can't be taken back.
