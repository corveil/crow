# What each merge costs

The Scorecard's **Pipeline** and **Evals** cards, and `crow get-merge-numbers`, answer two questions without an audit ([crow#1982](https://github.com/corveil/crow/issues/1982), part of #1970): how much CI does it take to merge a PR here, and do the evals still pass? When a pipeline number jumps, the repo gets one card in the Inbox.

The numbers are per repo, whoever opened the PRs. They rank no one.

## Pipeline

For each repo, one row per UTC day for the last 30 days:

| Number | Key | Target | How it is counted |
|---|---|---|---|
| Full suites per merged PR | `suites_per_merged_pr` | ≤ 1.5 | Every full suite that started that day, over the PRs merged that day. Suites on PRs that never merge count too. |
| Unasked suites on held PRs | `unasked_suites` | 0 | Full suites on a PR Crow may not merge, started by a branch update or by a label other than `ci:full`. |
| Branch updates per merge | `branch_updates_per_merge` | ≤ 1 | Merges of the base into a PR branch, and rebases that change nothing else, over the PRs merged that day. |
| Ship to merge | `ship_to_merge_minutes` | ≤ 30 | The median time a PR was on Ship, not a draft and in need of no review, from its first approval to its merge, for the PRs merged that day. What Crow, CI and the agents took. |
| Waited for a person | `person_wait_minutes` | none | The median of the rest of the time from first approval to merge, over the PRs that had any. `needed_person` says how many that was. |

The targets for suites and unasked suites come from #1970. The targets for updates and Ship to merge are first guesses, and so are the alert limits below: change them in `MergeNumbers.swift` once there are weeks of days to judge them by.

**A number that can't be given is `null`, drawn "–", never 0.** That is a day with no merges, no approvals, no PR that waited for a person or no held PR. Unasked suites are also `null` on any day before this Crow began noting which PRs are held. Both waits and `needed_person` are `null` on a day counted by an older rule, until it is counted again, and over any days that include one.

**The number at the top of a repo** covers its newest days that hold at least five merges between them, going back a week at most. Its **normal** is the median day of the 14 days before those, and needs at least five days with merges and 15 merges.

### Who a PR waited for

Crow merges a PR only while it is on [Ship](automation.md#the-merge-setting), not a draft and its review passes [the merge gate](automation.md#the-merge-gate). So the time from a PR's first approval to its merge is split in two:

- **Ship to merge** runs while nothing is missing from a person: updating the branch, the full suite, the place in the queue, a red check and its fix, the fix after a change request, and the merge. It is the automation's own speed, and it alerts.
- **Waited for a person** is everything else: nobody had chosen Ship yet, someone took the PR off Ship, it was a draft that a person had to mark ready, or it needed another review. It is shown so you can tell the two apart. It has no target and never alerts.

A PR that was on Ship before its approval and needed no second review waited for nobody. One that Crow never could have merged counts only as waiting for a person: a person pressed **Merge PR** while it was on Ask me, or while its approval was of an older commit.

**When a PR needs another review** follows the merge gate's rule for a PR on Ship, read back from GitHub's timeline:

- **From the first push its approval wasn't kept through**, until the next approval or change request. GitHub moves an approval to the new head when it keeps it, and the gate reads the same field: a branch update that keeps the approval starts no wait, and one that loses it does ([When an approval goes stale](automation.md#when-an-approval-goes-stale-crow1973)). What came after the approved commit is read from the order of the PR's commits, not from their dates, so a fix written before an update and replayed on top of it counts. Checks that run or fail meanwhile don't change whose time it is.
- **While a review is asked for**, from a person or a team, also when someone else has approved. An App isn't a person, so a request to one doesn't count.
- **After a change request it is the agent's turn**, so that time is Ship to merge, until new work is pushed or that reviewer is asked again. A branch update isn't new work. From then until the reviewer answers, it is a person's.
- In a repo that [merges without review](automation.md#the-merge-gate), an approval that wasn't kept is no wait, unless GitHub requires a review there. A review asked for or a change request still is.

GitHub can't tell everything, so:

- A push counts from when its commit was made or last replayed, or from the force-push. GitHub doesn't give the time of an ordinary push. So a fix committed before a change request and pushed after it, as it was, doesn't count as the answer: asking for review again does.
- When the approved commit is no longer in the PR's history, a branch update is taken to keep the approval, as it usually does, and new work to end it.
- crowd doesn't know which team was asked or reviewed, because reading that takes a permission its GitHub sign-in may not have. Each removed request takes one team off, and the next approval or change request from anyone answers all of them.
- Days from before the gate asked for an approval of the newest commit (December 2026) are counted by today's rule too, so they compare with newer ones.

Ship is read from the `crow:merge` label on GitHub, so it also counts for PRs of another person's Crow, and for days when crowd was off. Crow leaves that label off a Ship PR that has `ci:full`. For those, crowd notes the setting itself, when it is chosen and every minute. Without either record, such as for another person's PR that got `ci:full` first, the whole time counts as waiting for a person.

### What a full suite is

- **Where `ci:full` gates the suite** (a repo with the `CI Gate` check whose PRs use the label), it is a run of the gated workflow that started while `ci:full` was on the PR. Without the label the same workflow starts, skips its jobs and stops at the gate, so that run isn't a suite.
- **Everywhere else**, all the workflows one push or label starts are one suite.

A cancelled suite counts, because it took runners until then.

### Checking a day against GitHub

```bash
gh run list -R acme/api --created 2026-03-20 --event pull_request -L 1000 --json databaseId --jq length
crow get-merge-numbers --repo acme/api | jq '.pipeline.repos[0].days[] | select(.day == "2026-03-20")'
```

With one ungated workflow the two agree. They differ when:

- the repo is gated: `gh run list` also lists the runs without the label and the other workflows;
- a push starts several workflows: they are several runs and one suite;
- `unmatched_runs` isn't 0: no PR was found for those runs, so they are in no other number;
- the day isn't over (`complete` is `false`): crowd's last read can be 15 minutes old.

### Where the numbers come from

crowd reads each repo's workflow runs and PR timelines from GitHub about every 15 minutes, starting three minutes after it launches, and only for days that can still change. It counts from GitHub and not from what it saw itself, so a suite cancelled between two polls counts, and so do one another person's Crow started and any from while crowd was off. The first read of a repo covers 30 days and can take a few minutes.

It reads the ten repos with the most session PRs in the last 30 days and names the others under `not_read`. It waits while fewer than 1,000 points of GitHub's GraphQL limit are left. When a read fails, the repo keeps its days and shows the `error`.

GitHub can't say later which PRs were held, and not always which were on Ship, so crowd notes both itself, every minute: the open PRs set to [Hold or Ship](automation.md#the-merge-setting) that live sessions on this machine own. A PR stops being held when it merges or closes, or when its session completes or is archived.

Two limits:

- crowd reads a PR's last 100 commits, labels, force-pushes and draft changes, and its last 100 reviews and review requests. On a PR with more, the earliest ones are missing.
- On a repo that took up `CI Gate` in the last 30 days, the days before it show no full suites, because no PR had the label yet. That lowers its normal until those days are gone.

The days, those notes and standing alerts are in `merge-numbers.json`, beside crowd's `store.json`. If the file is damaged or deleted, crowd counts the 30 days again. Only the notes on held and Ship PRs are lost. When the rule for the waits changes, as it did when they were split and when later reviews became a person's time, the file keeps its notes, and its 30 days are counted again once, at the repo's next read. A standing Ship to merge alert goes, because its normal was the old rule's. In a repo that isn't read any more, the waits stay `null` until those days are gone.

### When a number jumps

A repo gets one card in the Inbox, with a line per number, when

- a suites, updates or Ship to merge number is at least 1.5 times the repo's normal, over its target, and up by at least 0.5 suites, 0.5 updates or 15 minutes; or
- a held PR got an unasked suite in the last 24 hours.

The card stays, without repeating itself, until the number is back within 1.25 times normal or meets its target, or until you press **Dismiss**. A dismissed alert still shows on the Scorecard, and the card comes back only for a new one: another number that jumps, the same one again after it recovered, or another unasked suite. A standing alert keeps the normal it was raised against for 14 days, so a jump that lasts doesn't become the normal and clear itself. A repo with too little data for a normal never alerts on a rate.

Jobs that keep failing are in the same place ([crow#1980](https://github.com/corveil/crow/issues/1980)).

## Evals

For each suite, the last run on this machine: its date, model and commit, each case's passes, and the change since that case's last earlier run on the same model.

| Suite | Run it, from a checkout of this repo | Results |
|---|---|---|
| [Merge simulator](development.md#the-merge-pipeline-simulator) | `bash evals/run-simulator.sh` | `~/.cache/crow-simulator/`, or `$CROW_SIMULATOR_EVALS_DIR` |
| [Field evals](field-evals.md) | `evals/field/run.py run` | `~/.cache/crow-field/`, or `$CROW_FIELD_EVALS_DIR` |
| [Skill evals](skill-evals.md) | `bash evals/run-skills.sh` | `~/.cache/crow-skill-evals/`, or `$CROW_SKILL_EVALS_DIR` |

If you move a folder, set its variable where crowd runs too.

- **Crow never starts an eval.** The card only reads those folders. The field and skill evals use your Claude subscription, and nothing runs them on a schedule.
- A suite that never ran here says so and shows its command.
- A field run compares versions of the text. The card shows the last `--arm`, the one being tried.
- A case marked as expected to fail is listed, and left out of the total.
- A run that is still going, or was stopped, says it isn't finished.
- A damaged result is counted and named. The card then shows the newest run it can read.
