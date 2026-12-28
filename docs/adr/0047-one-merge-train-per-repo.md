# 0047 — One merge train per repo writes every `ci:full`, branch update and merge

- **Status:** Accepted
- **Date:** 2026-12-26
- **Deciders:** @dhilgaertner

## Context

Five parts of Crow move an approved PR toward `main`, each on its own clock: the auto-merge watcher merges it, auto-rebase updates it when it falls behind, the review skill adds `ci:full` when it approves, the CI queue controller takes that label off and puts it on another PR, and `/crow-ci-queue` does the same from a Manager. None knows what the others are about to do. On a repo whose `main` takes only up-to-date branches, each merge then makes the suites of the other PRs worthless.

The merge pipeline simulator (crow#1974) puts a number on it: 4.5 full suites per merged PR when eight are approved at once, 1.88 with the CI queue on, 2.17 with two Crows. The target is 1.5.

## Decision

Each repo has **one merge train** in `crowd`. It is the only part of Crow that adds or removes `ci:full`, updates a branch because it is behind, or merges.

- **On the train** are the repo's Ship PRs ([0045](./0045-one-merge-setting-per-pr.md)) of live work sessions, approved ones first, then the oldest. A PR on Ask me or Hold isn't on it, so it never gets a suite.
- **One PR at a time has the turn** where the base takes only up-to-date branches: it is updated, given `ci:full`, tested and merged before the next. Elsewhere no merge makes another PR's suite worthless, so there are no turns and no updates, and each approved PR goes as soon as it can.
- **A merge needs the whole merge gate**, read again right before it, on the head it checked. GitHub auto-merge is never armed, so GitHub never merges on its own rules instead.
- **Content stays with the PR's agent.** A conflict, a red suite or a stale approval makes the PR "needs you" and passes the turn on. The train never edits, rebases or fixes a branch.
- **It ships in two parts.** Part 1 (crow#1978) runs in shadow behind the `merge.trainShadow` trial: it plans every step and logs it beside what happened. Part 2 (crow#1983) lets it act and turns the five parts above off.
- **Shadow is a missing part, not a check.** The writes are a separate `Actuator` that crowd's train isn't given, and there is no live one in the code. Only the simulator has one, so the code it judges is the code that will act.

## Consequences

- With the train in charge, every simulator scenario stays at or under 1.5 suites per merged PR (1.0 in five of seven), with none on a held PR and no merge the gate would refuse.
- One place answers "why isn't this merged yet?": the PR's place, state and reason, on the session's CI chip and on the Merge train page.
- One PR at a time means the last of eight waits for seven suites. Testing them in batches could shorten that, and is left out until the plain train has run.
- A PR holds its turn only while it gets somewhere: 10 minutes stuck, or 30 when its suite has passed and only a review is missing, because the next merge would waste that suite.
- Two people's Crows still have two trains. Before a train starts a suite it waits, for up to 45 minutes, for one that isn't its own. That keeps two of them from undoing each other's work, without either knowing the other's order.
- The state is one file beside crowd's store. Nearly everything in it can be read from GitHub again, so a restart goes on where it was, and a lost file costs at most a turn.
- Until part 2, the five parts keep acting, so what happens isn't what the train planned. The comparison counts a suite that another PR's merge out of turn forced separately, and leaves out PRs that merged before the train got to them, or to the commit that merged.
- Shadow costs GitHub reads: about one GraphQL query per Ship PR a minute, and none while fewer than 1,000 points are left.

## Amendment, 2026-12-27: it acts, repo by repo (crow#1983)

- **Acting is a setting per repo**, `mergeTrain.actingRepos`, empty at first. `crowd` reads it again right before each write, so turning it off needs no restart. The other writers ask the same setting before each of theirs, so a repo always has one writer.
- **There is a live `Actuator` now.** `crowd`'s train gets it at start, and the setting decides, per repo, whether a planned step is taken. This replaces "shadow is a missing part": one process acts in some repos and plans in others.
- **On the train, where it acts, is every PR the auto-merge watcher would merge**, not only those of live work sessions. The watcher leaves the repo to the train, so a PR the train left out would never merge.
- **The review skill's `ci:full` step and `crow-ci-queue` are gone**, everywhere. Where no train acts, the CI queue adds the label to the PRs it takes while it is on, and the auto-merge watcher to every other Ship PR that lacks only its suite. A PR no session here owns needs a person to add it. So does one without a `Crow-Session` trailer where the train acts: the train leaves that label on, and waits for that suite as for another person's.
- **The CI queue controller stays**, for repos where the train doesn't act. It can go once every repo acts.
- **Merge PR puts a PR at the front** and doesn't merge at once. Since nobody watches that merge, it needs an approval of the PR's newest commit, whichever session was clicked. The click stands in for the label and the trailer, never for the review.

## Alternatives considered

- **Extend the CI queue controller.** It owns only the label, and leaves updates and merges to the watchers, which is the problem.
- **GitHub's merge queue.** It tests the merged result in its own runs, which the `ci:full` gate would skip, and it doesn't know Ship, Ask me and Hold, or the approval rule of a repo that requires none.
- **A dry-run flag checked before each write.** One forgotten check writes to GitHub.
- **Switch straight over.** The simulator's afternoons are invented. A few days beside the real thing shows what they left out.

## References

- Tickets: [crow#1978](https://github.com/corveil/crow/issues/1978) (part 1), [crow#1983](https://github.com/corveil/crow/issues/1983) (part 2), epic [crow#1970](https://github.com/corveil/crow/issues/1970)
- Related ADRs: [0040](./0040-judgment-in-skills-mechanics-in-crowd.md), [0045](./0045-one-merge-setting-per-pr.md)
- Docs: [the merge train](../merge-train.md), [the simulator](../development.md#the-merge-pipeline-simulator)
- Code: `Packages/CrowEngine/Sources/CrowEngine/MergeTrainPolicy.swift`, `MergeTrain.swift`, `MergeTrainLog.swift`
