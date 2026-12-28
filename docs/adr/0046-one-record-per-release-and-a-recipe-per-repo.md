# 0046 — One record per release, and a recipe for how each repo releases

- **Status:** Accepted; amended 2026-12-27 (crow#2016, watching; crow#2017, the card; crow#2018, approving and the tag; crow#2019, going on after a failure, and one release at a time; crow#2020, the skill; crow#2021, checks that wait for a date)
- **Date:** 2026-12-26
- **Deciders:** @dhilgaertner

## Context

A release takes about 13 steps, over two skills, two pages, two folders and the chat. Nothing in `crowd` knows that a release exists, so nothing can watch it, show it or guard it, and the operator carries news between the steps. In 20 days they typed about 30 release prompts ([#1996](https://github.com/corveil/crow/issues/1996)). How a repo releases is worked out again for every release, and a red run has to be read by an agent each time, because in some repos the run ends red although its deploy passed.

The operator approved a design for one release flow ([the comment on #1996](https://github.com/corveil/crow/issues/1996#issuecomment-8101342263), epic [#2013](https://github.com/corveil/crow/issues/2013)). This ADR records it. The code that comes with it ([#2015](https://github.com/corveil/crow/issues/2015)) is the part the rest stands on: the record and the recipe. It acts on nothing.

## Decision

**`crowd` keeps one record per release and one recipe per repo. `crowd` does the fixed steps, one skill judges, and the operator approves.**

**Who does what** ([ADR 0040](./0040-judgment-in-skills-mechanics-in-crowd.md) applied to releases):

| | |
|---|---|
| `crowd` | Lists the changes, pins the commit, pushes the tag once, follows the run, checks what is live |
| The skill | Says what each change means, its risk, the blockers and the tests; says why something failed |
| The operator | Approves whatever touches production |

**The operator's five decisions:**

1. Approvals happen on Crow's card, not in chat.
2. `crowd` pushes the tag, not an agent.
3. Approving the tag ships everything that has no hold and no open question.
4. One approval covers the listed read-only checks for a release.
5. An approval from a signed-in phone counts.

**The record** is one repo, one version, one commit, named `owner/name@version`.

- It holds the changes, holds and questions, the approvals (who, when, for exactly what), each action and its outcome, the run, what is live, the tests, the session and the page's link.
- A plan can move to another commit only when asked to, and not at all once Crow has done something for it. An approval names the commit and recipe version it was given for, so it covers nothing else.
- A hold blocks the release, not one change: a pinned commit can't leave a change out.
- A record can wait for others: "B waits until A is live". A circle is refused.
- `origin` decides which tags and branches exist, as they are now, not what is left of them in the clone. A version it already has can't be planned.
- Planning again keeps a start the operator or an agent chose. A start Crow found can move to a newer tag, and says so.

**The recipe** says what a tag starts, which job is the deploy, how to tell what is live, which jobs are known to be red, what is published when nothing deploys, and the **lane**: the production system the repo shares with others, where only one deploy may run at a time.

- It is data. `crowd` takes three kinds of check: a GitHub job, an `https` version URL, and the files on a GitHub release. Anything else is refused with a reason, a shell command and an unknown key included. A recipe is drafted from what is in the repo, and anyone who can merge there can change that. A check that needs a command is run by the session's agent, under the operator's approval of reads.
- Each change adds a version, and an approval belongs to one version. So a changed recipe is a draft again, and a record's recipe version always says what it was planned with.

**Where they live:** `releases/` in Crow's Application Support folder, one JSON file each, mode 0600, written through a temp file that is flushed to disk and then renamed. Not in the development root, where a sandboxed agent can write: these files say what was approved and what was already done.

**A file that can't be read** is moved aside to `….json.corrupt`, and that release or recipe then fails with where the file is, until a person repairs or deletes it. Crow never starts it over by itself. Read as empty, it would forget a tag that was already pushed.

**Watching (amended 2026-12-27, [#2016](https://github.com/corveil/crow/issues/2016)).** `crowd` follows each planned release by itself and writes what it saw to the record.

- It only reads GitHub: the one function that calls it can only send a `GET`, and a test fails on anything else.
- The recipe's deploy job decides, not the run. What isn't known is `cant_tell`, with a reason, and never becomes a failure by itself. A deploy job the run doesn't have is `cant_tell` too: the recipe may have the name wrong, and "production is unchanged" would then be false.
- It judges by the repo's newest recipe, a draft included, not by the plan's. A tagged release can't be planned again, so a wrong recipe could otherwise never be put right for it. An approval still covers only the version it names.
- A version URL is read only after the operator allowed that address for that repo, in the web UI. The yes is kept apart from the recipe, which an agent writes. Like the AWS profiles, this stops a mistake and not a determined agent.
- The record lists the read-only checks a release needs and marks those added after the plan. That is the evidence for decision 4.

**The card (amended 2026-12-27, [#2017](https://github.com/corveil/crow/issues/2017)).** A release shows as one card in its session and at most once in the Inbox.

- `crowd` works out the steps, the words and whether it waits on the operator (`ReleaseCard`), and `crow release show` prints them. The page only draws them, so the card, the Inbox and the CLI can't disagree. It adds one thing: whether the session waits on an AWS sign-in.
- It is Crow's own card, not a component an agent shows, so nothing an agent draws can pass for it.
- Risks, checks, baselines and tests are in the record as notes the session's agent makes (`crow release note`). Crow shows them and runs none. A check counts only for the commit it was made at.
- A plan with no check noted isn't ready to tag. Nobody has looked at it yet, and "ready" would say someone had.

**Approving, and the tag (amended 2026-12-27, [#2018](https://github.com/corveil/crow/issues/2018)).** Behind the trial flag `release.approvals`, off by default, the operator approves on the card and `crowd` pushes the tag.

- **An approval is for what the card showed.** The page sends back what it showed, and `crowd` refuses it when that differs from what is true now. It holds who, when and exactly what, and it ends with the commit. A recipe's approval is for one version, and belongs to the repo.
- **It has an id that is known before the click** (`tag-1`, `recipe-3`), so a second click, or another device, finds the first one instead of making another.
- **`crowd` counts the 10 seconds, not the page.** A hold, a question, a failed check or a new plan ends the approval in that time.
- **The entry comes before the push**, in one step with the last check. So a cancel comes either before it or too late, and a restart knows that a push may have gone out.
- **The push creates or fails:** `--force-with-lease=refs/tags/<version>:` says the ref must not exist, for one full ref at one full commit. Nothing in `crowd` moves or deletes a tag.
- **A restart never pushes.** An approval that wasn't used is ended. A push whose end isn't known is settled by asking `origin`, never by pushing again. Only git's or GitHub's plain rejection of the tag is a refusal: a connection that drops makes git fail too, and the tag may be there.
- **It covers one run.** A test that changes something, or a finding, needs another approval to run or be filed again. A check that only reads doesn't.
- **The session is told**, one message each, kept in the record until it is delivered. `crow release show` is what the skill goes by; the message only wakes it.
- A record that uses any of this is `schema` 2. One that doesn't stays at 1, so an older Crow can still read it.

**Going on after a failure (amended 2026-12-27, [#2019](https://github.com/corveil/crow/issues/2019)).** Behind the same trial.

- **What changes production is an approval; what doesn't is a choice.** Run again, cancel and roll back are approved like a tag: an id known before the click, what was shown, once. "Fix it in the next version" or "Keep waiting" only says how to go on, and counts for the state it answered.
- **`crowd` asks GitHub Actions for two things only:** the failed jobs of one run again, and the end of one run. One type names both, and there is no third. The entry comes before the request. A lost answer, or a restart, is settled by reading the run's attempt, never by asking again. Running the same run again leaves the tag alone.
- **A cancel is judged by how the run ended**, not by GitHub's answer to the request, which can come too late.
- **`crowd` doesn't roll back.** The commands differ per repo, and `crowd` takes none from an agent. The session writes them, the operator approves those words, the session runs them. Other words end the approval. That it is done is the session's word, and the card says so.
- **A lane is worked out from the records, never kept as a lock.** Who goes first follows from what each release is doing, so a restart needs no cleanup, and nothing can be left locked by a crash. An approval is checked and written in one store transaction, so of two at one moment the second finds the first. What can't be read locks.
- **Whatever holds a lane can be ended by the operator**, on the card or with the roll-back's result. A roll-back holds for the attempt of the run it took back: a later attempt deploys anew. One reported while the deploy still ran says nothing, since the deploy may have finished over it. One that failed, or whose approved commands changed before a result, leaves production unknown, so it holds until the operator answers.
- **That doesn't hang on a session or on GitHub.** The primary Manager stands in for a session that is gone, with the card and as the one that is told, but only while the release holds a lane. Once GitHub couldn't be asked for a day, the release can be closed from any state in which it may be deploying.
- **One rule says whether a later version took over:** same series, and tagged after it. The card, its buttons and the lane share it, so a release that others wait for is never shown as finished, and one that waits for an answer asks for it.
- **A recipe that changes during a deploy frees nothing:** a tagged release counts in every lane its recipe named since the plan, whether it holds the lane or waits to be run again or rolled back.
- **What a release leaves open moves by itself**, in the transaction of what caused it, and each side keeps where it went or came from. Doing it again moves nothing twice.
- A record that uses any of this is `schema` 3.

**The skill (amended 2026-12-27, [#2020](https://github.com/corveil/crow/issues/2020)).** One skill, `crow-release`, does the judging, with one page per record.

- It works out nothing Crow already knows. Its helper saves `crow release show` and hands on the short form.
- The page is for reading, and for a word on one change. It approves nothing. A hold or a question set there is on the record once the skill reads the page back: until then Crow doesn't know, so the skill reads it back first, each time it wakes.
- It asks nothing in chat that the card asks. A release that was tagged with no plan has no card, and is the one exception.
- With the trial off it prepares a release and stops before anything that touches production. It doesn't fall back to approvals in chat.
- After a failure it says what production serves, why it failed and which of the card's ways on it recommends. It starts none of them. For a roll-back it writes the commands, and runs them once they are approved.

**Checks that wait for a date (amended 2026-12-27, [#2021](https://github.com/corveil/crow/issues/2021)).** Behind the same trial. The skill says what has to wait and how many days; `crowd` keeps the clock (`ReleaseSchedule`).

- **The times are in the record, and are worked out from when the version went live.** The clock itself remembers nothing that matters, so a time that passed during a restart or while the Mac slept is simply past at the next look.
- **The record names the session before the session opens**, in one step with the last look at what is due. So two looks, or a restart in between, can't start two sessions for one check. A session that a restart kept from opening is taken off again.
- **One session per workspace for all that is due.** A Manager belongs to one workspace, and what it may reach comes with that.
- **`crowd` runs no check.** It starts a session for those whose test an approval covers, and the skill asks the card again before each one. The skill leaves a check to the session that has it.
- **A session that waits for an AWS sign-in is neither idle nor failed.** One that ends without a result is tried again twice, an hour apart. Then the operator is asked, because a third identical failure is no news and each one costs a session.
- **A start that fails is a try too**, ten minutes apart, whatever the reason: no workspace, a launch that failed, or a Manager that never took its prompt. The record keeps it, so the limit holds over a restart. `crowd` deletes such a Manager: it does nothing, and it mustn't take its prompt later, beside the next one.
- **The operator's answer stays.** A session can't change it, only open the check again. It is a message that must be acted on, so the primary Manager gets it when the release's session is gone. So is an approval to file a finding.
- **`crowd` closes a release only when nothing is left:** every test and check has a result, and none failed. It is marked as closed that way, and opens again when that stops being true. A close by a person doesn't.
- **An open check goes on with its test**, and counts from when the next version is live: what it looks for has to be seen there. One whose test stays has nothing to look at, so it is no longer needed, with the reason.
- The daily job of the older skill goes once its folder says that nothing is left, or once `crowd` keeps that release's clock. A job that someone changed is left alone.
- A record that uses any of this is `schema` 4.

**No verb tags, approves or deploys.** `crow release` plans, holds, asks, orders and shows. The approvals' RPCs are taken from the web UI only, and have a written reason in the parity ledger instead of a verb ([ADR 0016](./0016-cli-control-plane-parity.md)). There is no MCP tool either.

## Consequences

**Easier.** Watching (#2016), the card (#2017), the approvals (#2018) and the lanes (#2019) read and write one place, and survive a restart. What a repo's red job means is written down once.

**Harder.** Someone has to write each repo's recipe, and approve it again when it changes. The skill drafts it (#2020), and the operator approves it on the card. A repo whose live version only an AWS command can tell has an empty `live`, and Crow says so.

**Live with.**

- Having no approve verb prevents mistakes, not a determined agent: one that runs as the operator can call Crow's local API, or push a tag itself. For a hard limit, use GitHub's tag rules or required reviewers on the deploy environment.
- Two people's Crows keep separate records. Only the tag is shared. So a lane holds back only the releases planned in the same Crow.
- With the trial off, nothing keeps the clock of a later check. A release that has no record never had one.
- A release whose failed test nobody settles stays open until it is closed or replaced.
- A roll-back that was approved and never reported keeps its lane locked until someone reports it. Freeing it after a while would let a deploy run into it.
- A plan needs a local clone and GitHub, and it fetches `origin` into the clone. If GitHub can't say which pull request each commit came from, nothing is recorded.
- Tags with a `/` or `@` in them, and repos that deploy on merge without a tag, aren't covered.
- A field added to the record later must be optional or raise its `schema`. An older Crow refuses a newer schema and leaves the file alone.
- The recipe's format is stricter: any new key or kind of check must raise the recipe file's `schema`, an optional one too. An older Crow refuses what it doesn't know, so without that it would move a newer recipe aside as damaged.

## Alternatives considered

- **One file for all releases, as the dispatch ledger has.** One damaged byte would lose every release's approvals and actions.
- **The development root, beside the page registry.** A sandboxed agent can write there.
- **Let a recipe name a command.** It would cover every repo, and run whatever the last merge put there.
- **Ignore keys a recipe doesn't know.** A misspelled `known_red` would then turn a good release into a failed one without a word.
- **Count down in the page.** Closing it would cancel the tag, or two pages would each push one.
- **Push again after a lost reply, since the push can't move a tag.** It would be safe, and it would still act on an approval whose ten seconds and last check are long past.
- **Keep a lock file per lane.** A crash would leave it behind, and someone would have to decide that it is stale. The records say the same.
- **Free a lane when a deploy takes too long.** It may still be going on.
- **Let `crowd` run the approved roll-back commands.** It would then run whatever an agent wrote, with the operator's rights and outside the agent's own permission checks.
- **A scheduled job per release, for its later checks.** The skill had that. A job starts a Manager every day whether or not something is due, misses its time while the Mac is off, and nobody deletes it when the skill doesn't get to it.
- **A clock that sets a timer for each check.** Timers are lost with the process, and drift while the Mac sleeps. A look every minute at times on disk does neither.
- **Keep it in the skill.** A skill can't watch a run while no session is open, or make sure a tag is pushed once.
- **Start over when a record can't be read, as the dispatch ledger does.** There the worst case is a budget that resets. Here it is a second deploy.

## References

- Issue: https://github.com/corveil/crow/issues/2015
- Related ADRs: [0012](./0012-tests-never-touch-live-data.md), [0016](./0016-cli-control-plane-parity.md), [0037](./0037-decision-pages-publish-items-as-data.md), [0040](./0040-judgment-in-skills-mechanics-in-crowd.md)
- Guide: [`docs/releases.md`](../releases.md)
- Skill: `skills/crow-release/`
- Code: `Packages/CrowCore/Sources/CrowCore/Release/`, `Packages/CrowEngine/Sources/CrowEngine/ReleaseRecipe.swift`, `ReleaseStore.swift`, `ReleasePlanner.swift`, `ReleaseRPCSupport.swift`, `ReleaseWatcher.swift`, `ReleaseWatchJudge.swift`, `ReleaseCard.swift`, `ReleaseApprovals.swift`, `ReleaseRPCApprovals.swift`, `ReleaseTagger.swift`, `ReleaseRecovery.swift`, `ReleaseRecoveryOffers.swift`, `ReleaseRPCRecovery.swift`, `ReleaseRunner.swift`, `ReleaseLane.swift`, `ReleaseHandOn.swift`, `ReleaseLaterChecks.swift`, `ReleaseRPCLater.swift`, `ReleaseSchedule.swift`, `ReleaseOldJobs.swift`, `Packages/CrowDaemon/Sources/CrowDaemon/ReleaseRPCHandlers.swift`, `ReleaseMessenger.swift`, `ReleaseScheduleHost.swift`, `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/release-card.js`, `release-approve.js`
