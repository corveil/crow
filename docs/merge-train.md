# The merge train (trial)

One train per repo decides, for every PR you set to **Ship**, when its branch is updated, when it gets `ci:full`, and when it merges ([ADR 0047](adr/0047-one-merge-train-per-repo.md), crow#1978).

**In this version it only plans.** It writes down each step it would take, beside what happened to the PR, and changes nothing on GitHub. The auto-merge watcher, auto-rebase and the CI queue go on as before. A later version ([crow#1983](https://github.com/corveil/crow/issues/1983)) takes over from them.

## Turning it on

```bash
crow flag on merge.trainShadow --days 14
```

or Settings → Experimental → Trials. `crowd` looks within a minute, and then every minute. `crow flag off merge.trainShadow` stops it; the log stays.

## Who is on it, and in what order

The open PRs of `active` and `inReview` work sessions, each on its session's branch, set to Ship ([the merge setting](automation.md#the-merge-setting)). Approved ones come first, then the oldest. PRs on Ask me or Hold aren't on it, and neither is one whose session is [snoozed with no end time](automation.md#snooze).

Where the base branch requires up-to-date branches, one PR has the **turn**, and only it is updated and tested. It goes to a PR that can merge as it is, then to one whose suite has passed or is running on its current commit, then to the first in order. Where the base doesn't require that, there are no turns: nothing is updated, and each PR goes as soon as it can. A rule that can't be read counts as required.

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
- Before it starts a suite, the train waits up to 45 minutes for a suite running on a PR that isn't on it: another person's, or one of yours on Ask me. It doesn't wait for one on Hold, which won't merge.
- In a repo without the CI Gate convention no `ci:full` is planned, and `testing` means the PR's ordinary checks are running.
- While it only plans, a step nobody else takes for 30 minutes passes the turn on, so that one PR doesn't hide the plan for the rest. A PR that gave up its turn gets it back only when something about it changes, such as a new approval, a PR leaves the train, the base moves on, or the PR holding the turn needs a new step. With nobody acting, the plan goes quiet.

## Where it shows

- **The Merge train page** (`#/merge-train`, a sidebar pill while the trial or the CI queue is on): each PR's place, state and reason, what merged today, and the comparison below. A repo stays there for a week after its last PR merged. While the [CI queue](ci-queue-controller.md) is on, its queue and buttons are there too.
- **The CI chip on a session**, with the `ci.fullChip` trial on: `Train 2 of 5 · ready`, or beside the label, `ci:full · running · train 1 of 5`. The tooltip says why it waits, and a click opens the page. While the CI queue is on, the chip shows the queue's place instead, because the queue is what adds the label.
- `crow merge-train status [--repo owner/name]`.

## Comparing the plan with what happened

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

Beside crowd's `store.json`: `merge-train-log.jsonl`, both sides of the comparison for 14 days, and `merge-train.json`, whose turn it is and what was last seen. Delete them and the train starts afresh. Each step also goes to `crowd-automation.log` as `merge-train: … would: …` or `… happened: …`.

## Limits

- github.com only, as for the CI queue.
- One train per person: two Crows on one repo have two.
- It reads each Ship PR once a minute, and skips a minute when fewer than 1,000 GitHub GraphQL points are left.
