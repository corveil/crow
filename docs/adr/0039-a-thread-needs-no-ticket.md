# 0039 — A thread needs no ticket, and a ticket still needs a diagnosis

- **Status:** Accepted
- **Date:** 2026-12-20
- **Deciders:** @dhilgaertner, @dgershman

> **Later change (#1984).** Settle, auto-settle and sidebar groups were removed. Where this ADR says a thread is settled, read snoozed with no end time; nothing hides an idle thread by itself, and the idle clock in rule 4 no longer has an unsettle. The sidebar nests a thread under its parent instead of grouping it.

## Context

[ADR 0031](./0031-observations-are-diagnosed-before-they-become-tickets.md) decided that an observation stays raw at its source until a Crow session that has the code diagnoses it, and that every diagnosed ticket meets [the ticket standard](../ticket-standard.md). That ADR covers how work becomes a ticket. It says nothing about work that never becomes one.

Crow already starts sessions with no ticket, but no ADR names them:

- `/crow-workspace` accepts natural language with no ticket (`skills/crow-workspace/SKILL.md:376`). Its PR step falls back to `gh pr create --fill` when there is no ticket number (`:720`).
- `+ New Manager`, `crow create-manager` and MCP `create_manager` start a Manager from a prompt alone.

Claude sessions can now run on the Agent SDK instead of in a tmux pane ([ADR 0035](./0035-sdk-runtime-for-claude-sessions.md)), so a session is cheap enough to start the moment a problem turns up. In the 2026-12-18 meeting the team compared Crow with T3 Code. There you type what you want, a session starts at once, and sessions can start other sessions. T3 Code calls these sessions threads:

> But really, when I find a problem, I should just kick off a thread right away. Like, like they bypass manager sessions by just like typing in what they want to do and it immediately just kicks off another session and sessions can can create their own other sessions.

Dustin Hilgaertner, 16:04. Earlier, at 15:43, he described threads that "get to PR" first, then use a catch-up skill to check whether an old thread is still needed, and "keep on snoozing" until they pop up again. Danny Gershman, at 16:10:

> I don't want it to be so tied down to tickets in some cases. Some of it was tied down to the board for example like the code review.

Read alone, ADR 0031 and the ticket standard look like the opposite of acting first. The standard opens by saying an observation "stays raw at its source" until a session diagnoses it (`docs/ticket-standard.md:5`). A reviewer, human or agent, who applies that to a PR with no ticket will ask for one. A coder who must diagnose first never acts first.

Two facts constrain the answer:

- **One session, one PR.** #946 asked for one session to carry more than one PR. It was closed as not planned, because Crow babysits only a session's PR link. On 2026-12-19 Danny put it this way: "it doesn't babysit multiple PRs, only the original." Epic #1808 gives each extra PR its own child session instead (#1823, #1833).
- **Crow's lifecycle grew around tickets.** Assignment, the Projects board columns and `crow:auto` all key on an issue ([`docs/automation.md`](../automation.md#lifecycle)). Even auto-complete starts from sessions that have a ticket URL (`Packages/CrowEngine/Sources/CrowEngine/SessionCompletionController.swift:82`), so a session with a PR and no ticket never completes when its PR merges (#1815).

So the gap isn't a conflict between two rules. ADR 0031 covers observations on their way to becoming tickets. No ADR says what a thread is, or when one has to become a ticket. Epic #1808 builds threads, and this ADR (#1809) is its first ticket.

## Decision

Crow runs **threads**: work sessions that start from a prompt, with no ticket. A thread needs no ticket and no diagnosis to start. Every ticket still meets ADR 0031.

1. **What a thread is.** A thread is a Crow work session started from a prompt with no ticket. It can start from a quick spawn (#1834), as a child of another session (#1823), or by hand (`/crow-workspace` with natural language). Like any work session, it gets its own worktree and branch ([ADR 0003](./0003-worktree-per-task-model.md)). Its anchor is its prompt and, once it opens one, its PR. A Manager or a review session is not a thread, and their rules don't change.
2. **A thread starts with no ticket and no diagnosis.** Acting first is allowed. The session reads the code it would have read for a diagnosis, and then changes it.
3. **ADR 0031 still governs every ticket.** Anything filed as an issue is a diagnosed ticket that meets the ticket standard, or a deliberate raw filing, which 0031 already allows. A thread is not an observation: its work is already under way. ADR 0031 applies to it only once it becomes a ticket under rule 4.
4. **A thread becomes a ticket, or links one, when any of these is true:**
   - it has been idle for 7 days and has no merged PR. Idle uses auto-settle's clock (#1827): the time since the latest of the thread's start, its last prompt, the end of its last run and its last unsettle. Auto-settle waits while a PR is open, and rule 4 doesn't;
   - it needs another person to act, such as a decision, an answer or work only they can do. Asking for review of its own PR doesn't count, but a PR that then sits for 7 idle days meets the first trigger;
   - it is set aside for later rather than finished. Settling a thread that isn't finished sets it aside, and so does snoozing it indefinitely. A snooze to a set time (#1828) doesn't set a thread aside, because the thread comes back on its own. But the idle clock keeps running while a thread is snoozed, so a thread snoozed for 7 idle days or more meets the first trigger when it wakes.

   Whoever runs the thread applies rule 4, in one of two ways. Both end with the ticket linked to the thread (`crow set-ticket --session <thread> --url <ticket>`, or `crow add-link --type ticket`):
   - **Link the ticket that already covers the thread.**
   - **Diagnose the thread.** From a Manager, run `/crow-diagnose` on a plain-text observation: the thread's prompt, its PR if it has one, and what it has found so far. `/crow-diagnose` needs a Manager, and it writes its link back only to a FollowUp or a Scratch item, so link what it files to the thread by hand afterwards. For one ticket that is the ticket, and for an epic it is the epic. A duplicate outcome links the existing issue the same way. An outcome that files nothing, such as won't do, leaves the thread without a ticket, and the thread follows that outcome. A won't do ends it.

   No automation applies rule 4. Settle (#1827) and snooze (#1828) hide a thread without ticketing it. Catch-up (#1829), as specified, proposes only DROP or CONTINUE. None of them discharges rule 4. A thread that links a ticket is a ticketed session from then on.
5. **A thread's PR carries its own why.** The PR body gives the prompt, or a summary of it, and says how the change was verified. Review judges the PR on that. It doesn't send a PR back for lacking a ticket, but it can send one back for lacking the why or the verification.
6. **One session, one PR** (#946). A thread that needs a second PR starts a child thread for it (#1823). It doesn't open a second PR from the same session.
7. **Automation keyed on a ticket doesn't apply to threads.** That means the Projects board columns, `crow:auto` and assignment, which have no issue to act on. **Automation keyed on the PR link does apply**, the same as for any session: CI, review, auto-respond, rebase and merge babysitting, and `crow:merge`. Completion follows the PR too, so a thread completes when its PR merges or closes (#1815).

**Why:** a diagnosis exists so that someone who wasn't there can pick the work up. A thread's coder is the session that found the problem, with the code already open. A ticket written first would be a write-up nobody needs, and the prompt, the PR and its verification are record enough. A ticket becomes worth its cost again once the work leaves that session: when it stalls, when it needs someone else, or when it waits for later. Rule 4 names those moments.

## Consequences

- **Acting first is legitimate.** A problem found mid-session can be fixed in a child thread right away, with no Manager turn and no ticket. Review doesn't push back on the missing ticket.
- **The board under-counts work in progress.** A thread has no issue, so it isn't on the Projects board, in its columns or in the pipeline counts. The full picture of work in progress is the sidebar's sessions plus the board. Epic #1808 adds the places threads show up: grouping by parent in the sidebar (#1826) and a fleet view of every machine's sessions (#1825).
- **More sessions run at once.** Cheaper starts mean more live sessions, and each live Agent SDK session holds about 350 MB until it completes or is archived. Idle-park (#1818) parks an idle session's runner and resumes it on the next message or event.
- **Some threads never finish.** A session with neither a ticket nor a PR never completes on its own today (#1827). Settle (#1827) takes a thread off the active list by hand. Auto-settle does so after 7 idle days with no open PR, on the same idle clock as rule 4. Snooze (#1828) hides a thread until a set time. Catch-up (#1829) checks whether old work still matters, then proposes dropping it or continuing it.
- **ADR 0008's "sessions shipped" counts threads through completion.** [ADR 0008](./0008-ai-usage-efficiency-scorecard.md) counts sessions that reach `completed`, ticket or not, so a thread counts once its PR merges or closes and it completes (#1815). A thread that is settled or dropped without completing never counts. Rule 6 keeps one PR per session, so splitting work into child threads raises the count only as much as it raises the number of PRs.
- **The PR body carries the explanation the ticket used to carry.** Reviewers and the release review read a thread's why, and how it was verified, from its PR. A thread's PR has no closing issue, so there is no "Verify after release" section for `/crow-release-review` to reuse. `/crow-workspace`'s `gh pr create --fill` fallback only copies commit messages, so it doesn't meet rule 5 yet. The tickets that build threads (#1823, #1834) change the PR body. `/crow-review-pr` reads the PR's title and body (`skills/crow-review-pr/SKILL.md:91`) and never asks for a ticket. It doesn't check for rule 5's why and verification either, and no ticket teaches it to yet.
- **Rule 4 is the owner's job, and nothing enforces it.** No ticket in epic #1808 automates it. Settle (#1827) and snooze (#1828) hide a thread instead of ticketing it. Catch-up (#1829) has no ticket verdict, and it runs on a 3-day idle clock. So auto-settle can hide a thread that rule 4 says should become a ticket, and the thread stays out of sight until someone applies the rule. A third catch-up verdict, ticket, would make catch-up the enforcer. Teaching `/crow-diagnose` to take a session as its source, and to link the ticket back to it in Step 8, would remove the manual link. No ticket covers either yet.
- **ADR 0031 keeps its text.** Its Status line now says this ADR scopes it. The ticket standard gains one sentence saying a thread needs no ticket until rule 4 applies.

## Alternatives considered

- **Amend ADR 0031 itself.** That would put two decisions in one record: how an observation becomes a ticket, and when work needs a ticket at all. Scoping 0031 from a new ADR leaves its text as decided and records the change on its Status line, the way 0001 records 0035.
- **Require a Scratch item for every thread.** Scratch ([ADR 0026](./0026-native-pre-ticket-idea-list.md)) holds ideas before they become tickets, and a Scratch item would give every thread a record. But it is the same paperwork one step earlier. A thread's prompt and PR already are its record, and every spawn would need a second write that nobody reads. Scratch stays the place for ideas nobody is working on yet, and its Ticket button still runs `/crow-diagnose` ([ADR 0029](./0029-scratch-ticket-opens-a-manager.md)).
- **Keep requiring tickets.** The board would stay complete, and the ticket automation would cover every session. But every fix found mid-session would wait for a diagnosis and a Manager turn, which is the overhead the 2026-12-18 meeting wanted gone. Crow also doesn't work that way today: natural-language `/crow-workspace` already starts work sessions with no ticket.
- **File a raw ticket for each thread when it starts.** This keeps the board complete without a diagnosis. But it fills the tracker with the undiagnosed tickets ADR 0031 exists to stop, most of them for work that will have merged before anyone reads them.
- **Let one session open several PRs.** This was #946, closed as not planned: Crow babysits one PR link per session. Child threads give each PR its own session and its own babysitting.

## References

- Ticket: [#1809](https://github.com/corveil/crow/issues/1809), part of epic [#1808](https://github.com/corveil/crow/issues/1808)
- Built on this ADR, in epic #1808: #1823 (ticketless child sessions), #1834 (start a session from the sidebar), #1815 (a ticketless session completes when its PR merges), #1818 (idle-park), #1827 (settle), #1828 (snooze), #1829 (catch-up), #1833 (catch a second PR)
- Related issues: [#946](https://github.com/corveil/crow/issues/946) (one session, one PR; closed as not planned), [#1605](https://github.com/corveil/crow/issues/1605) (start safe work without a human gatekeeper)
- Standard: [`docs/ticket-standard.md`](../ticket-standard.md)
- Related ADRs: [0003](./0003-worktree-per-task-model.md), [0008](./0008-ai-usage-efficiency-scorecard.md), [0026](./0026-native-pre-ticket-idea-list.md), [0029](./0029-scratch-ticket-opens-a-manager.md), [0031](./0031-observations-are-diagnosed-before-they-become-tickets.md) (scoped by this ADR), [0035](./0035-sdk-runtime-for-claude-sessions.md)
- Code and skills: `skills/crow-workspace/SKILL.md`, `skills/crow-diagnose/SKILL.md`, `Packages/CrowEngine/Sources/CrowEngine/SessionCompletionController.swift`, [`docs/automation.md`](../automation.md)
- Source: meeting `72d1d2fa-91f8-4882-a16e-ba2ec5605b15` (2026-12-18, 15:42–16:14) · Crow Future Triage, Kick off (2026-12-20)
