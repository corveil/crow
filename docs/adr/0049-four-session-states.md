# 0049 — A session is in one of four places, and crowd decides which

- **Status:** Accepted
- **Date:** 2026-12-26
- **Deciders:** @dhilgaertner

## Context

The sidebar had up to eight headings: Jobs, Active, Working, Reviews, In Review, Paused, Snoozed and Completed. They mixed three questions: what kind of session it is, where its PR is, and whether it is set aside. None of them answered the one the operator opens the sidebar with, "what waits on me?". A session that needed them could sit under five of the eight.

The answer existed, in pieces. The row's pill knew about questions, the Inbox about SDK requests, `list-sessions-live` about a blocked merge, the completed list about a review with no verdict. The browser put them together, so the CLI, MCP, the snooze rules and the Inbox's count each had their own idea of it.

There were also four ways to set a session aside: paused, snoozed, settled (removed in crow#1984) and leaving it alone.

## Decision

The sidebar has four headings: **Needs you**, **Working**, **Later** and **Done**. crowd works out what each session needs the operator for, once, in `SessionNeeds`, and sends it on every session row as `needs_you` and `state`. The sidebar, the Inbox and its count, the CLI, MCP and the snooze rules all read that.

- **Working is every open session that needs nothing**, idle ones included, with the running ones first. The header says Idle for one that is.
- **Snooze is the one way to set a session aside.** `paused` is no longer stored: a paused session loads as active and snoozed with no end time. The word is still accepted by `set-status` and MCP, and means that.
- **A session the operator snoozes with no end time is held** (`Session.isHeld`), as a paused one was: Crow doesn't continue its cut-short turn, drive its job run, or put its PR on the CI queue (crowd's or the `crow-ci-queue` skill's, which crow#1983 has since retired) or the merge train until the snooze ends. The operator chose this over a snooze that only hides, so that nothing paused starts working again after the upgrade. A timed snooze and the move after a week idle hold nothing.
- **A session idle for 7 days is snoozed by crowd**, with no end time. That snooze also ends when the agent has worked again, even for a turn that started and ended between two checks. `sidebar.moveIdleToLater` turns it off.
- **A snooze ends when a new need appears.** What was already there when it began is remembered (`snoozeKnownNeeds`), so a session snoozed with a blocked merge isn't woken by it. Needs are told apart by what they are about, not only by their kind (`SessionNeed.ids`): a deploy that was slow and has now failed is new, and so is a second PR beside the first. The same reason again, such as the same dirty worktree at a later commit, isn't. Crow's PR verdicts are in memory, so after a restart one that is missing may only not have been found yet. It is forgotten once Crow has looked and it isn't so (`IssueTracker.unsettledNeeds`), not after a fixed time.
- **`status` stays**: `active`, `inReview`, `completed`, `archived`. It drives retention, tickets and automation, and In Review is about the PR. It is a line on the row now.

The same 24 invented sessions before and after, [on a desktop](./assets/0049-sidebar-desktop.png) and [on a phone](./assets/0049-sidebar-phone.png).

## Consequences

- One number, beside Needs you, on the Inbox and on the phone's ☰, answers "what waits on me?", and `crow list-sessions | jq '.sessions[] | select(.state == "needs_you")'` gives the same list.
- A new reason to need the operator is added in one place, and the sidebar, the Inbox, `needs_you` on CLI and MCP rows, and the snooze pick it up.
- MCP's `list_stuck_sessions` stays separate. It answers "what is stuck?", which includes failing checks nobody has to act on yet, and the fleet report sends its reasons to Corveil by name.
- An idle session has no heading of its own, so a long Working list is running sessions followed by idle ones. After a week the idle ones leave.
- The Inbox lists terminal sessions and PR trouble too, which it can only describe and link to, not answer.
- `crow list-sessions` reads each terminal agent's state and each PR's merge verdict for every row. All of it is already in memory.
- An older Crow reading the store sees a snoozed session where it had a paused one. It doesn't lose it.
- For the first 5 minutes after crowd starts, a snooze doesn't compare agents and PRs with what was there, because neither has been read yet. A merge that blocks in that window wakes its session after it, unless nothing was recorded for the session yet, as with one that was paused: then what Crow is still finding out counts as already there.

## Alternatives considered

- **A fifth heading, Idle.** It makes the common case, a session you have simply finished with for now, a place to look. Nothing there asks for anything, so it only pushes Later and Done down.
- **Idle sessions straight to Later.** Then Later would hold what you set aside on purpose and what merely stopped a minute ago, and every finished turn would hide its own reply.
- **Compute it in the browser, as before.** The CLI and MCP would still disagree with the page, and a snooze couldn't wake with every browser closed.
- **Replace `status` with the four states.** Retention, auto-complete and the ticket board need to know a PR is in review, or that a session was archived, whatever it needs from you.

## References

- Ticket: [crow#1987](https://github.com/corveil/crow/issues/1987), part of epic [crow#1971](https://github.com/corveil/crow/issues/1971)
- Related ADRs: [0016](./0016-cli-control-plane-parity.md), [0045](./0045-one-merge-setting-per-pr.md)
- Docs: [the sidebar's four sections](../automation.md#the-sidebars-four-sections), [Snooze](../automation.md#snooze)
- Code: `Packages/CrowEngine/Sources/CrowEngine/SessionNeeds.swift`, `Packages/CrowCore/Sources/CrowCore/Models/SessionNeed.swift`, `Packages/CrowPersistence/Sources/CrowPersistence/PausedSessionMigration.swift`, `Packages/CrowDaemon/Sources/CrowDaemon/Resources/web/session-needs.js`
