# CI queue controller (experimental)

The CI queue controller runs the [`/crow-ci-queue`](../skills/crow-ci-queue/SKILL.md) skill's policy inside `crowd`, with no agent in the loop (crow#1787). It is experimental and **off by default**.

On a repo that follows the CI Gate convention (ADR 0082, today `corveil/corveil`), the full `test.yml` suite runs only while a PR carries `ci:full`, and `crow-review-pr` adds that label when it approves. When several session PRs are approved at once, they all run the suite together: they fight over the runners, and since `main` requires branches to be up to date, every merge throws the others' runs away. The queue runs those PRs one at a time per repo.

The skill did this from a Manager, and every turn of it was mechanical: about 30 of one night's turns only re-armed a watcher. The controller does the same work deterministically, and asks the operator only the questions that need a person, as notifications with buttons.

## Turning it on

- **Settings → Experimental → CI queue →** *Serialize the ci:full suite across session PRs*, or
- `crow ci-queue set --enabled true`.

It needs the auto-merge watcher (`crow automation set --auto-merge-watcher-enabled true`): the queue never merges anything itself, so with the watcher off no holder ever merges.

Turning it off (`crow ci-queue set --enabled false`) stops every queue write at once. Every PR is left as it is: at most one carries `ci:full` per repo, and it merges on its own. From then on approvals add `ci:full` in parallel again, as without the queue.

While it is on, `/crow-ci-queue` refuses to run: `queue.sh normalize`, `advance` and `watch` exit `2`, and `status` reports `controller_enabled: true`. A skill watcher armed before you turned the controller on re-checks every poll and exits `EVENT=CONTROLLER_ON`, and the skill then stops for that repo instead of acting on its next event. One queue per repo.

## The policy

It is the skill's, unchanged:

- **One holder per repo.** Only one queued PR per repo carries `ci:full`. Removing the label from the others cancels their in-flight runs (`test.yml` runs with `cancel-in-progress`), which frees their runners straight away.
- **Queued** means: an open PR linked from an `active` or `inReview` work session that isn't [snoozed with no end time](automation.md#snooze), whose head branch is that session's branch, set to **Ship** ([the merge setting](automation.md#the-merge-setting); it carries `crow:merge`, unless Ship was chosen while it had `ci:full`), in a repo that follows the CI Gate convention (one of its PRs has a `CI Gate` check, or carries or has carried `ci:full`; a repo seen following it stays queued for a day, so a just-pushed head with no checks doesn't drop it). Every other PR is reported and never touched: Dependabot, teammates, PRs from another branch, and session PRs on **Ask me** or **Hold**. A PR on Hold is never queued, even while it still carries `crow:merge`.
- **Order:** the operator's order first, then oldest first. A queued PR is **ready** when it is open, not a draft, its review passes, not conflicting, and not held.
- **Its review passes** on [the merge gate's](automation.md#the-merge-gate) review rule: an approval of the PR's head, with no review request pending. GitHub leaves that decision empty on a PR nobody else reviewed, so the queue also follows the repo's workspace lists (crow#1909). In a repo on `mergeWithoutReviewRepos`, an empty decision passes when at least one check has reported, no change request stands and no review request is pending. If the repo is also on `selfReviewRepos`, `crow/review` must have passed on the PR's head; while it is missing, pending or failing, the PR isn't ready and the reason names `crow/review`. A red `CI Gate` never holds a PR here: it stays red until the PR gets `ci:full`. A repo on neither list needs the approval. `crow merge-gate --pr <url>` prints the same answer under `review`.
- **Holder:** the ready PR carrying `ci:full` whose suite is furthest along: passed and not behind, then running or pending, then failed, then "the suite didn't run"; ties go to the first labeled. Once a PR holds, it keeps holding while it carries `ci:full`, even when another PR's suite gets further (the skill's `normalize --keep`).
- **Advance:** with no holder, the next ready PR is updated from its base if it's behind (`gh pr update-branch`), until a fresh compare says 0 behind. Its approval is re-checked, the queue waits up to 90 seconds for the new head's own unlabeled run to start (so that run predates the label and its fail-closed `CI Gate` is never counted), and then it adds `ci:full`. Each step is one poll, so a slow update never blocks another repo.
- **A failed holder keeps its label** and holds the queue. Removing the label would start an unlabeled run whose expected red replaces the real failure. Crow's respond-to-failed-checks asks the coder to fix it; when that toggle is off, the controller sends the same fix prompt itself. The fix push re-runs the suite on the new head.
- **The queue never merges.** The holder merges through its own Ship setting.
- **Which runs count:** only suites of the gated workflow created at or after the latest `ci:full` label event. A lone `CI Gate` red with every job skipped is "the suite didn't run", not a failure.

## What happens on each event

| Event | Action |
|---|---|
| The holder merged or closed; a queued PR became ready; a queued PR got `ci:full` | Rebuild the queue, strip the extras, advance |
| Another queued PR got `ci:full` (usually an approval) | Strip it, keep the holder |
| The holder's labeled suite failed | Keep the label, wait for a new head |
| `ci:full` is on but the suite skipped (a push raced the label) | Remove and re-add `ci:full`, once per head |
| Green for 15 minutes, not merged, and `BEHIND` | Update the branch, once per head. If the update fails, hold the PR and tell you (see below): the next poll strips it and runs the next PR |

It polls every 60 seconds, and every 15 while a PR is being advanced.

## Decisions that need you

Each arrives once as a **CI Queue Needs You** (`ciQueueDecision`) notification. Its buttons are in the notification center (the bell) and on the [Merge train page](merge-train.md#where-it-shows), and each is a `crow` verb too:

| Question | Buttons | Verbs |
|---|---|---|
| The holder's suite failed and no new commit landed in 45 minutes | **Keep waiting** (45 more minutes) · **Skip (hold it)** | `crow ci-queue ack` · `crow ci-queue hold` |
| Someone removed `ci:full` from the holder | **Re-add** · **Skip** · **Stop queue** | `crow ci-queue relabel` · `crow ci-queue hold` · `crow ci-queue stop` |
| A new session PR is on Ask me | **Ship** · **Hold** | `crow set-autonomy --session … ship` · `crow set-autonomy --session … hold` |
| Green for 15 minutes but not merging, not behind (the merge gate holds it, or the watcher is off) | **Open PR** | — |

While a "`ci:full` was removed" question is open, that repo's queue waits: nothing is re-added or advanced until you answer. The queue never re-adds the label unasked; whoever removed it may have meant it.

The PRs on Ask me that are there when the controller first reads a repo count as seen and are not asked about; they are listed in the queue view with the same two buttons. A PR on Hold is never asked about, and gets no button to queue it.

The controller also tells you, with a button, when it couldn't update a PR's branch, whether it was next in line or a green holder that fell behind (it holds that PR and moves on; **Release** puts it back), and when it stripped a PR whose suite had failed.

### PRs you labeled by hand

You and the coder sessions share one GitHub identity, so the queue can't tell a `ci:full` you added for early signal from one an approval added. The rule is explicit, per PR: **let it run**. A queued PR that isn't the holder loses its `ci:full`; when it wasn't ready (not approved yet, a draft), no approval put the label there, so the notification offers **Let it run**. That puts `ci:full` back and keeps the PR outside the queue: never stripped, never labeled, never the holder, and it doesn't count as contention. `crow ci-queue let-run --repo R --pr N` does the same; `crow ci-queue release` puts it back in the queue.

### Stale reads

GitHub's reads can lag a write by seconds: twice in one night the skill saw a PR "get `ci:full`" right after it had stripped it. Before it strips another PR, the controller confirms from that PR's own label events that the latest `ci:full` event is a `labeled`. A label list that still shows `ci:full` after an `unlabeled` event is left alone and logged as a stale read. Label changes the controller made itself are not read as someone else's for two minutes.

## Your controls

Per repo, on the Merge train page (the sidebar shows its pill while the queue is on; Settings → Experimental → CI queue links to it) or with `crow ci-queue`:

- **Hold** (`hold`): never labeled; stripped if it carries `ci:full`. **Release** (`release`) undoes hold and let-run. This hold is the queue's own and temporary: the PR stays set to Ship. To stop Crow from merging it, set it to **Hold** in its session (or `crow ci-queue leave`, which does the same).
- **Move first** (`order`): put a PR at the front.
- **Stop for this repo** (`stop`) / **Start** (`start`): no queue writes in that repo while stopped.

They persist in the repo's queue file, `{devRoot}/.claude/ci-queues/{owner}-{name}.json`, the same file the skill reads (`order`, `hold`), with the controller's own fields beside them: `run` (let-run PRs), `manual` (PRs an earlier version left to be merged by hand; still read, no longer written), `stopped`, and `holder`, the PR the controller last labeled or kept, so a restart can still tell "someone removed `ci:full` from the holder" from "nothing is running". A write keeps fields it doesn't know. A malformed queue file stops all queue writes in that repo until it's fixed, rather than releasing PRs you held. The skill's `add` list (queue a PR with no session) is kept but not used: the controller queues only session PRs.

## Status

`crow ci-queue status [--repo owner/name]` prints each repo's queue as `crowd` last read it: the holder and why, the queue in order with each PR's readiness reasons, the PR being advanced and its phase, the let-run PRs, the PRs not set to Ship (`manual_merge`), other PRs carrying `ci:full`, unreadable PRs, open decisions with their buttons (`actions[].cli`), and the last ten things it did. `ignored` lists the session PR links it doesn't take, with the reason. Every action is also logged to `crowd-automation.log` with a `ci-queue:` prefix.

## The CI chip on a session (trial)

With the `ci.fullChip` [trial flag](trial-flags.md) on (`crow flag on ci.fullChip`, or Settings → Experimental → Trials), a session whose PR is open, in a repo that follows the CI Gate convention, shows one CI chip in its header (crow#2007). Its sidebar row shows the same chip as an icon in the PR pill, with the words in the tooltip and the aria label. A parent session's chip for a child's PR shows the icon too. The flag ships off, and with it off nothing changes.

| Chip | When |
|---|---|
| `Waiting for ci:full` | No label. The tooltip gives the queue's reasons when it has any: "not approved yet", "held by the operator", "2 PRs ahead of it in the queue", "the queue is stopped for this repo". |
| `CI queue: next` | No label, and the queue picks it next. |
| `CI queue: updating` | The queue picked it: it is updating it from its base, waiting for its head's run to start, or has just added the label. |
| `ci:full · running` | Labeled, and a check is still running or the suite has no result on this commit yet. |
| `ci:full · passed` | Labeled, and the latest `CI Gate` run passed. |
| `ci:full · failed` | Labeled, and the suite failed. The tooltip names the failed checks. |

- The label states come from the PR status `crowd` already polls, so they show with the CI queue off, and on a PR the queue doesn't have. The queue states need the queue on. A labeled PR never shows a queue state. With the queue off and the [merge train](merge-train.md#where-it-shows) on, the chip gives the PR's place on the train instead, beside the label when it has one.
- The chip takes the place of the checks part when both would say the same thing: "No checks" that is only the missing label, or the labeled suite's own result. A red check outside the suite keeps its own part beside the chip.
- It follows a label change on the next PR status refresh, and a queue change on the browser's next poll (every 4 seconds). It makes no GitHub calls of its own.
- "Follows the convention" means the PR has a `CI Gate` check or `ci:full`, the queue has it, or another session's PR in the same repo does.

`crowd` sends the facts as `ci_full` on each `list-sessions-live` row, only while the flag is on. The queue's part is a `CIQueuePlace` (`waiting`, `next` or `updating`, with reasons). The merge train fills in the same shape, with a `train` part: `place`, `of`, `state`, `stop` and `shadow`.

## Fail closed

- A queued PR it can't read might be the one running the suite, so a repo with an unreadable queued PR gets no writes that poll.
- A malformed queue file blocks writes in its repo.
- Turning the flag off mid-advance adds no label: a PR updated from its base but not yet labeled stays unlabeled.

## Limitations

- **Updating a self-reviewed PR's branch needs a new `crow/review`.** The verdict is on one commit, and an update makes a new head. A PR that was behind stops being advanced after its update, and a green holder that fell behind loses its `ci:full`; each is ready again once `crow/review` passes on the new head.
- **In memory:** which notices were sent, "keep waiting" answers and which Ask me PRs were asked about. A `crowd` restart can re-ask a question once.
- **GitHub only**, `github.com` PR links through `gh`, like the skill. A PR link whose repo isn't a plain `owner/name` (letters, digits, `-`, `_`, `.`) is not tracked, and no `gh` call is made for such a repo.
- **GitHub's native merge queue** would need a redesign of the ADR 0082 label gate (see the skill). Out of scope.
- **Retiring the skill** waits until the controller has proven itself.
