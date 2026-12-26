# 0036 — Shared jobs: one definition both operators see, fired once per period

- **Status:** Accepted
- **Date:** 2026-12-08 (amended 2026-12-11, [#1709](https://github.com/corveil/crow/issues/1709): job state)
- **Deciders:** @dhilgaertner, @dgershman

## Context

A job ([CROW-317](https://github.com/corveil/crow/issues/317)) lives in one machine's `{devRoot}/.claude/config.json` (`AppConfig.jobs`). That machine's `crowd` fires it on a 30 s tick (`JobScheduler.tick`). The due test is `nextRunDate(after: lastRunAt ?? createdAt) <= now`, and `lastRunAt` is written back into the same file. Nothing exports, imports, syncs or leases a job.

So two operators who both want a daily job, such as the backlog brief or the release review, have two bad options:

- **One of them owns it.** It runs only while that machine is up, and the other operator can't see it.
- **Both add it.** It fires twice per period, once per machine, because each machine has its own `lastRunAt`.

[#1607](https://github.com/corveil/crow/issues/1607), part of epic [#1605](https://github.com/corveil/crow/issues/1605), asks for a **shared job**. It has one definition that both operators' Crow show, with who last ran it and when. Exactly one machine fires it per period, whichever one is up. Local jobs don't change.

Any design has to answer five questions:

1. Where does the shared definition live, and how does an edit reach the other machine?
2. What is "a period"? Two machines in different time zones, with clocks that may disagree, have to compute the same answer.
3. What makes the second machine stand down? This is the lease.
4. What happens when no machine is up at the scheduled time?
5. Where does "last run by X at T" come from?

Questions 2 and 4 have the same answer whatever the store is, so they're settled first, under **Shared mechanics**. Questions 1, 3 and 5 depend on the store and the lease, which are the choice, under **Options**.

### Shared mechanics (whichever store is chosen)

**A period key replaces `lastRunAt`.** A shared job is due when its current period has no claim. Each machine computes the key from the definition alone, so both get the same key:

- `dailyAt(hour, minute, weekdays)`: the calendar date of the scheduled fire in the job's time zone, for example `d2026-12-08`. The key is the date rather than the instant, so moving the time from 09:00 to 09:30 doesn't open a second period that day.
- `interval(seconds)`: `i<from>-<n>`, where `from` is the job's `periodsFrom` in Unix seconds, `n = floor((now − periodsFrom) / seconds)` and `n ≥ 1`.

A period runs from its scheduled fire to the next one.

**Periods count from `periodsFrom`, and a schedule edit moves it.** `periodsFrom` is set when a definition enters the shared repo, by `job add --shared` or `job share`. Any later edit to the schedule or its time zone moves it to the time of that edit, and always forward, even from a machine whose clock is behind. So:

- Creating, sharing or rescheduling a job never fires it on the spot. The first period opens at the first scheduled time after `periodsFrom`.
- An interval edit starts a new grid, and the new keys carry the new `periodsFrom`, so they never repeat a key the old schedule claimed. For example, an hourly job created at T0 and changed to every 2 h at T0+20.5h runs next at T0+22.5h, under a new key. It neither goes silent until the old index catches up nor reopens a period that was already run.
- A daily key is still the date, so a day that already ran stays run, whatever time it is moved to.

**A shared interval job runs on a fixed grid.** A local interval job fires N seconds after its last run. A shared one fires at `periodsFrom + n × seconds`, whichever machine ran the last period, so sharing a local interval job changes when it runs.

**Every shared job has an explicit time zone.** `dailyAt` uses `Calendar.current` today, which is the zone of whichever machine fires it. A shared job stores an IANA `timeZone`, defaulting to its creator's, so 09:00 is the same instant on both machines.

**Clock skew changes who wins, not how many fire.** The key comes from the schedule, not from the firing machine's clock. A machine with a fast clock tries a little early, and the lease still lets only one machine through.

**At most once by construction.** A machine fires a shared job only after it wins that period's lease. A machine that can't reach the store can't claim, so it doesn't fire; it fails closed. The guarantee is **at most once per period**, and **at least once** if one participating machine is up, can reach the store and can launch the job. If the launch fails after the claim, the period is spent. The other machine doesn't retry it. The failure shows on the machine that claimed it, and `crow job run` fires the job by hand.

**When no machine is up, nothing fires.** The first participating machine to come up while that period is still current claims it and fires it late. A period that ends with no machine up is skipped and never replayed. This is the same catch-up-once behaviour local jobs have today.

**Local jobs are untouched.** A job's `shared` flag defaults to `false`. An unshared job keeps `lastRunAt`, `config.json` and today's due test exactly as they are.

### Options

#### Option A: a git ref in a repo both operators push to

- **Where the definitions live.** Each machine's `config.json` names one shared repo (`sharedJobs: {workspace, repo}`), and Crow uses that local clone's `origin`. The definitions are one `jobs.json` file, sorted and pretty-printed so it diffs well, in the tree of the commit at `refs/crow/jobs`.
- **How an edit reaches the other machine.** An edit is a compare-and-swap push: `git push --force-with-lease=refs/crow/jobs:<sha-read> origin <new>:refs/crow/jobs`. If that push loses a race, Crow refetches, reapplies the edit and pushes again. Each daemon fetches `refs/crow/*` every two minutes and after each of its own edits.
- **The lease.** To claim period P of job J, a machine creates `refs/crow/runs/<J>/<P>` with `git push --force-with-lease=refs/crow/runs/<J>/<P>: origin <commit>:refs/crow/runs/<J>/<P>`. An empty expected value means the ref must not already exist (git-push(1)), and the server checks the old value under its ref lock. So when two machines push at the same moment, exactly one succeeds.
- **History.** The claim commit has no parent and carries trailers: `Crow-Machine:`, `Crow-Operator:` and `Crow-Claimed-At:`. "Last run by X at T" is the job's most recent claim. The machine that wins a claim prunes the job's older claim refs. A claim ref must outlive any chance of its period coming round again, or a second machine could create it anew and win the same period, so pruning ranks claims by when they were made, never by key. It always keeps the claim just won, the newest 30, and every daily claim from the last three days.
- **Why refs outside `refs/heads` and `refs/tags`.** These refs don't appear in the branch list. They don't trigger `on: push` CI or tag-driven release workflows, and they don't run into branch protection on `main`.

Easier:

- No server change. All of it ships in one Crow PR.
- It works for any Crow user who has a shared git remote. Corveil isn't required.
- It uses the git credentials `crowd` already uses to clone job repos on demand (`JobRunner.cloneJobRepo`).
- Definitions are diffable text with history.

Harder:

- The design depends on the git host accepting refs outside `refs/heads` and `refs/tags`. On a host that refuses them, an edit or a claim reports the refusal, and nothing fires.
- Each claim is a network round trip of a few seconds.
- Run history is thin: who claimed the period and when, with no outcome recorded.
- Shared jobs are visible only through Crow or `git ls-remote`.

#### Option B: Corveil worker definitions and the worker-runs claim

- **Where the definitions live.** A shared job is a Corveil `worker_definitions` row (`class=user`) of a new kind, `crow_job`, whose manifest is the Crow job spec.
- **Scheduling.** Corveil's trigger scheduler already enqueues one `worker_runs` row per due period ([Corveil ADR 0054](https://github.com/corveil/corveil/blob/main/docs/adr/0054-one-worker-model-actions-are-user-workers.md), [0060](https://github.com/corveil/corveil/blob/main/docs/adr/0060-worker-definitions-action-sot.md)).
- **The lease.** Every `crowd` connected to the org ([ADR 0020](./0020-first-class-corveil-integration.md)) polls `GET /api/worker-runs?claimable&kind=crow_job` and claims a run; the first claimer wins on the server ([Corveil ADR 0014](https://github.com/corveil/corveil/blob/main/docs/adr/0014-action-crow-runner.md)). The machine heartbeats while the session runs and completes the run on `.done`. This is the loop [#801](https://github.com/corveil/crow/issues/801) described.
- **History.** History is the `worker_runs` rows: who claimed each run and when, plus its outcome. It is visible in Corveil as well as in Crow.

This option needs Corveil changes, which go in a separate Corveil PR, as #1607's Shape asks:

- the `crow_job` kind and its manifest;
- the trigger vocabulary. Corveil schedules daily, weekly, intervals of 5 min to 24 h ([Corveil ADR 0013](https://github.com/corveil/corveil/blob/main/docs/adr/0013-action-interval-schedules.md)) and 5-field cron ([corveil/corveil#2906](https://github.com/corveil/corveil/issues/2906)). Cron covers Crow's weekday sets, such as `0 9 * * 1,4`. The gaps are time zones and short intervals: Corveil's daily and cron schedules run in UTC, while a shared job needs its own time zone, and Crow allows intervals from 1 s;
- OAuth scopes for the Crow connected app, which today has only `orgs.read` and `keys.provision`, so that it can read and write definitions and claim runs;
- a staleness rule, so that a run queued while no machine was up isn't claimed a day late.

Easier:

- The atomic claim, the abandoned-lease sweep and run history are already built and already used by the Crow fleet.
- Both operators, and Corveil, can see the runs in one place.
- Run outcomes are recorded.
- It follows the direction set by #801.

Harder:

- It can't ship until Corveil does, so #1607's post-release check waits on Corveil.
- It works only for operators connected to the same Corveil org, with the `crow_workers` entitlement.
- Crow's schedule vocabulary has to be mapped onto Corveil's triggers.
- Crow gains a second job source, plus a claim, heartbeat and complete loop.

#### Option C: a lease file in a synced folder

The definitions, and `<job>/<period>.lease` files created with `O_EXCL`, live in a folder both machines sync, such as iCloud Drive, Dropbox, Syncthing or NFS.

**Not recommended.** `O_EXCL` is atomic only within one file system. A sync service copies files after they are written, so both machines can create the lease file before either sees the other's copy. The service then resolves the clash as a "conflicted copy", after both machines have already fired. This option can't give the once-per-period guarantee, which is the whole point.

## Decision

**Crow keeps shared jobs in a git ref store and fires each one through a ref-creation lease (Option A).** The operators chose it on 2026-12-08. It meets every acceptance criterion in one Crow PR with no server dependency, its lease is a true compare-and-swap on whichever host the operators already push to, and it works for Crow users without Corveil. Option B stays the better home if run outcomes and Corveil-side visibility come to matter more than host neutrality.

How it is built:

- **The store is a seam.** `SharedJobStore` (CrowEngine) has `load`, `loadLocal`, `update` (compare-and-swap, retried up to five times), `claim` (won, lost-to-holder, or unreachable) and `remoteDescription`. `GitSharedJobStore` is the production store. `InMemorySharedJobStore` backs tests. Option B could replace the git store later without touching the scheduler.
- **Definitions never enter `config.json`.** `SharedJobsService` holds the last fetch of `refs/crow/*` and refetches every two minutes and after every edit. A whole-config web Settings save therefore can't write a stale copy of another operator's edit back. Every shared edit is pushed before it is reported, and fails, changing nothing, if the repo can't be reached.
- **The scheduler claims, then launches.** On each 30 s tick, an enabled shared job whose current period isn't yet settled on this machine is claimed. Only the winner launches it. A lost period is remembered so the machine doesn't push again. An unreachable store backs off for two minutes. A machine whose config lacks the job's workspace never claims, so it can't spend a period on a launch that can't work. A manual `crow job run` claims no period.
- **Sharing doesn't double-run.** A job's periods count from the moment it is shared, so a job that already ran today on this machine waits for its next scheduled time. There's no claim to make, and so no gap between publishing and claiming for a tick to fall into. `job unshare` keeps the last claim as the local `lastRunAt`.
- **Every edit says who made it.** The shared store, never the caller, stamps each new or changed definition with a `sharedRecord`: `periodsFrom`, plus `editedBy` (the operator's git `user.name`), `editedOn` (the machine) and `editedAt`. The definitions commit is authored by the operator and names the jobs it changed, so `git log refs/crow/jobs` is the edit history.
- **Both machines should see one store.** Each machine uses its own clone's `origin`, so an operator working from a fork would silently get a separate set of shared jobs. `job shared-repo get` and Settings → Jobs show the remote URL, with any credentials removed, so the operators can check they match. Nothing enforces it.
- **Surface** ([ADR 0016](./0016-cli-control-plane-parity.md)): `job add --shared [--time-zone]`, `job edit --time-zone`, `job share`, `job unshare` and `job shared-repo get|set|clear`. The existing `job-*` verbs act on shared ids too. `job list` and `job get` add `shared`, `time_zone`, `last_run_at`, `last_run_by`, `last_run_machine`, `last_run_period`, `edited_by`, `edited_on`, `edited_at` and `periods_from`. Settings → Jobs shows a Shared jobs group with the same data and the share, unshare, enable, run and delete actions.
- **How a run went stays on its machine** (crow#1980). A claim says a machine took the period, not whether the run worked. The machine that ran it keeps that in `shared-job-runs.json` beside its store, so its operator's Inbox shows a shared job that keeps failing there. Nothing of it is published, and no schedule reads it.
- **Hygiene.**
  - Every push uses `--no-verify` and runs with `GIT_TERMINAL_PROMPT=0`.
  - Each git command gets at most 30 s, and a whole edit or claim at most 40 s, retries included, so it finishes inside the CLI's 90 s wait.
  - When the host rejects an edit's push, Crow refetches. If `refs/crow/jobs` moved, another machine published first, and the edit is reapplied. If it didn't move, the host refused the ref. That is reported as a refusal and not retried.

### Amendment — #1709: a shared job can open a fresh Manager, and keeps its state in the shared repo

A Manager loop such as `/crow-backlog-brief` reads what its last run left: the page's URL, the current round and its cards. A shared job's next period may fire on the other machine, where that state isn't. So a shared job may now target a **fresh Manager** (`.newManager`, opened by whichever machine claims the period), and a run of one keeps a small state directory in the same repo as the definitions.

- **Which targets can be shared.** `JobTarget.canBeShared` is true for `.repo` and `.newManager` and false for `.manager(sessionID)`. An existing Manager is a session on one machine, so a job that targets it is still refused, with the same message, by `job-add`, `job-share` and `job-edit`. The scheduler's tick skips a fetched definition that targets one, in case an older or hand-edited `jobs.json` has it.
- **The ref.** `refs/crow/state/<job-id>` (lower-case UUID) points at a commit whose tree is the state directory. Each save's parent is the version it replaced, so `git log refs/crow/state/<job-id>` is the state's history. It is mirrored into `refs/crow-remote/state/*` with the other refs.
- **Restore before the first prompt.** The run picks the Manager's session id up front, restores the state into `{devRoot}/.crow/managers/<session-id>/job-state/` (mode 0700, emptied first), and only then opens the Manager. Crow makes each folder below `{devRoot}` itself, opening every one with `O_NOFOLLOW`, so a link the agent left there from an earlier run is refused rather than followed, and it records the directory's device and inode. That is inside the fresh Manager's own folder, its working directory (`ManagerIdentity`, CROW-1281), so a sandboxed agent and its file tools can write it without leave. Under crowd's `$TMPDIR` they couldn't: Claude Code's sandbox gives the agent a `$TMPDIR` of its own and denies writes outside its working directories. The session's terminals get `CROW_JOB_STATE_DIR` while that directory exists, so a pane rebuilt later sees it too. A job with no state ref yet gets an empty directory. **A restore that fails fails the run, and no Manager opens**: a loop that started without its state would, for example, publish a second page. The period is spent, like any launch that fails after its claim.
- **Save after the run.** Once the last follow-up prompt has gone in and the Manager has been idle on two polls in a row (or its agent has exited, or the session is gone, or the six-hour follow-up cap passed), the run reads the directory it made and saves it with the same compare-and-swap as a definition edit: `--force-with-lease=refs/crow/state/<job>:<restored version>` (empty when there was none). Unchanged files push nothing. A missing directory is never saved, so it can't erase the state. **The run ends at the save.** Whatever the save's outcome, Crow then removes the directory and the run's record, so new panes no longer get `CROW_JOB_STATE_DIR`, and `/crow-backlog-brief`'s `state pull|push` exit 1 saying the run has ended. A second check in that Manager can't write state that nobody saves; the next run, or `crow job run`, carries on from the save. **A lost race isn't retried.** If another run saved since this one restored, this run's save is dropped and the newer state stays, because merging two runs' state is the loop's business, not Crow's.
- **Caps.** Regular files only, at most 1 MiB each, 4 MiB and 200 files in all, at relative paths with no `.`, `..` or empty component. A symlink, or a file of another kind, fails the whole save, so a run can't publish a file from outside its directory. `.DS_Store` is skipped. The restore checks the same caps against the tree before it reads a blob, so a hand-pushed state ref can't fill the disk.
- **The agent can't point crowd elsewhere.** The agent is sandboxed to its folder; crowd, which reads and pushes the directory, isn't. So the save never follows a link. It opens each folder from `{devRoot}` down with `O_NOFOLLOW`, and refuses a `job-state` whose device and inode aren't the ones it recorded: a symlink, or a folder made in its place. crowd holds the directory it made open from the restore to the save, so its inode can't be freed and handed to a folder made in its place, as ext4 would at once. APFS never reuses inode numbers, so a run resumed after a restart, which has only the recorded pair, is checked as surely there. The save walks the tree with `openat`/`fstatat` relative to the open folder, and reads each file from the descriptor it checked. A file with a second hard link is refused too, since its other name may be anywhere the agent could link from. Any of these fails the whole save, and nothing is pushed. (An agent run without the sandbox can write anything its user can, so this guards the sandboxed case, which is the one where the directory's location matters.)
- **A restart doesn't lose the save.** The restore writes a record of the run to crowd's own data folder, `job-state-runs/<session-id>.json` beside `store.json` (mode 0700, out of the agent's reach): the job, the version restored, and the directory's device and inode. The agent can't edit it to retarget a save at another job's state, another version or another folder. It is removed once the save is done. On the next start, the scheduler's first tick picks up every record left by a crowd that stopped mid-run. It saves that run's directory over the recorded version once the restored Manager's turn ends, or at once if the Manager is gone. A record that can't be read is logged as an unsaved run and removed.
- **Failures are logged, not surfaced.** A save that fails (unreachable, refused, over a cap, or lost to a newer save) is logged on the machine that ran it, naming the job and the Manager. The run has already ended by then, and the next run starts from the last state that was saved.
- **The page is the loop's.** A state that points at something one operator owns, such as `/crow-backlog-brief`'s claude.ai page, works across machines only if the other operator can use it too. The skill states that prerequisite: the page is shared with edit rights. A run that can't read or republish the page stops rather than publish a second one.
- **Housekeeping.** Each new run removes the state directories of Manager sessions that no longer exist, unless a run in this process is still restoring into or saving from that directory, or a record says a save is still owed. The Manager's own folder is left alone. Deleting or unsharing a job leaves its state ref; `git push origin :refs/crow/state/<job-id>` removes it.
- **No new trust boundary.** The state lives in the repo whose writers can already change any shared job's prompt, so being able to write a job's state grants nothing new. It is data the loop reads, and the loop has to treat it as input, as it already treats its own `.claude/` files. A shared run records no run locally, as with repo jobs: the period's claim is the record.
- **Out of scope.** Archiving the fresh Manager after its run, state for `/crow-release-review` and `/flag-audit`, and shared jobs that target an existing Manager.

## Consequences

- Two operators define a job once and it fires once per period on whichever machine is up. Each sees who ran it last, and on which machine.
- Shared jobs fail closed. A machine that is offline or cut off from the git remote doesn't fire them, and its local jobs keep running.
- A period whose launch fails after the claim is spent. Recovery is `crow job run`, not an automatic retry on the other machine. Run outcomes aren't recorded, only who claimed the period and when.
- Crow now writes refs into a repo the operators choose, with their git credentials. The host has to accept the `refs/crow/*` namespace, and each operator needs push access.
- **Push access to the shared repo is the power to run prompts on every participating machine.**
  - The scheduler fires whatever definitions it fetches, in the repo each one names.
  - Job sessions run in `--permission-mode auto` by default (`jobsAutoPermissionMode`).
  - `refs/crow/*` sits outside branch protection and code review.

  So any person, bot or token that can push to the shared repo can add or change a job, and it runs on every operator's machine. Choose a repo whose writers you would trust with that: in practice, the people who can already push code the operators run. The edit record and the commit author say who changed a job. But the editor's own Crow writes them, so they are a record, not proof. If this boundary turns out to be too wide, the next step is to hold back a new or changed definition until each operator has approved it on their machine.
- A schedule edit restarts the job's periods at the edit. The job waits for its first new scheduled time, so at most one run is skipped, and none is repeated.
- Every shared edit and every claim is a network round trip of a second or two. Edits ride the `/rpc` config lane, so a slow push briefly holds up other settings writes. `job share` and `job unshare` are laned per job instead.
- Local jobs are untouched: no new fields are written for them beyond the `shared: false` key, the due test is unchanged, and `crow job list` lists exactly the local jobs when no shared repo is set.
- The race tests run two `JobScheduler`s against one in-memory store, and against two clones of one bare repo in a temp directory ([ADR 0012](./0012-tests-never-touch-live-data.md)).

## Alternatives considered

- **Option B (Corveil worker runs) and Option C (a synced lease file).** See above.
- **A thin claims table in Corveil**, with an opaque definition blob and a unique `(job, period)` claim. This is a smaller server change than B, but it would add a second claim surface beside `worker_runs`. If Corveil is the store, B reuses what exists.
- **One designated leader machine runs every shared job.** It's simple, but it fails "whichever machine is up".
- **Copy the job to both machines and de-duplicate afterwards.** Both machines have already fired by then.
- **The GitHub API as a lock**, using an issue label or comment. It's specific to one host and rate-limited, and git refs give the same compare-and-swap on any host.

## References

- Ticket: [corveil/crow#1607](https://github.com/corveil/crow/issues/1607), part of epic [#1605](https://github.com/corveil/crow/issues/1605). Manager-targeted jobs are [#1606](https://github.com/corveil/crow/issues/1606), and auto kick-off is [#1608](https://github.com/corveil/crow/issues/1608).
- PR: [corveil/crow#1610](https://github.com/corveil/crow/pull/1610)
- Related: [#801](https://github.com/corveil/crow/issues/801) (Crow as a Corveil worker runner). Corveil ADRs [0014](https://github.com/corveil/corveil/blob/main/docs/adr/0014-action-crow-runner.md), [0034](https://github.com/corveil/corveil/blob/main/docs/adr/0034-retire-managed-worker-execution.md), [0054](https://github.com/corveil/corveil/blob/main/docs/adr/0054-one-worker-model-actions-are-user-workers.md) and [0060](https://github.com/corveil/corveil/blob/main/docs/adr/0060-worker-definitions-action-sot.md).
- Related ADRs: [0012](./0012-tests-never-touch-live-data.md), [0016](./0016-cli-control-plane-parity.md), [0020](./0020-first-class-corveil-integration.md)
- Code: `Packages/CrowCore/Sources/CrowCore/Models/SharedJobs.swift` (period keys, refs, claim trailers, `jobs.json`), `Packages/CrowCore/Sources/CrowCore/Models/JobConfig.swift`, `Packages/CrowCore/Sources/CrowCore/Models/JobState.swift` (state directory and caps, #1709), `Packages/CrowEngine/Sources/CrowEngine/ManagerJobRunner.swift` (restore and save, #1709), `Packages/CrowEngine/Sources/CrowEngine/SharedJobStore.swift`, `Packages/CrowEngine/Sources/CrowEngine/SharedJobsService.swift`, `Packages/CrowEngine/Sources/CrowEngine/JobScheduler.swift`, `Packages/CrowDaemon/Sources/CrowDaemon/SharedJobRPCHandlers.swift`, `Packages/CrowDaemon/Sources/CrowDaemon/LifecycleRPCHandlers.swift` (`job-*`), `Packages/CrowCLI/Sources/CrowCLILib/Commands/JobCommands.swift`, `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/settings-jobs.js`
