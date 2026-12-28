# 0045 — One merge setting per PR, and Crow does the merging itself

- **Status:** Accepted
- **Date:** 2026-12-26
- **Deciders:** @dhilgaertner

## Context

Four things could say whether Crow merges a PR: the `crow:merge` label, the full-send and full-stop modes behind a trial flag (crow#1817), a repo's or a self-review workspace's own switches, and the CI queue's list of PRs "left by hand". They could disagree, and reading one didn't tell you what would happen. A ticketless session was full-stop by default, so its approved PR sat there with nobody told.

GitHub was a fifth. In a repo that allows it, Crow armed GitHub's auto-merge, and from then on GitHub merged on the branch's protection rules, not on Crow's merge gate. In a repo that requires no review, that merged a PR nobody had approved.

## Decision

Each PR a session owns has one stored setting: **Ship** (Crow merges it when the merge gate passes), **Ask me** (Crow never merges it on its own, and asks the operator once it is approved) or **Hold** (Crow leaves it alone). Ask me is the default. Every automated reader follows it: the watcher, auto-rebase, both CI queues, the review skill and `crow merge-gate`.

- `crow:merge` mirrors the setting, both ways. crowd stores the label it last saw on the PR: a poll that sees something else saw a person change it, and a poll that sees the same while the setting says otherwise has a label to write.
- Crow never arms GitHub auto-merge. It merges the head the gate checked, with `--match-head-commit`.
- An agent may tighten its own session's setting and can't loosen it.
- The setting is stored on the session, but it is the PR's: sessions that link one PR hold the same one. A choice beats a default, and otherwise the stricter one applies.
- The older modes move over once: full-send to Ship, a chosen full-stop to Hold, a default full-stop to Ask me. The older field is still written, with Ask me as full-stop, so an older build reading the store merges nothing it shouldn't.

## Consequences

- One word on the sidebar row and in the header answers "who merges this?", and it is the same control on desktop, phone, CLI and GitHub.
- An approved PR on Ask me shows as needing you, instead of waiting unseen.
- Merges happen on Crow's poll, not the moment GitHub sees the last check. In the merge-pipeline simulator the median wait grew by 0.3 to 4.3 minutes. Nothing merges while `crowd` is down.
- A labeled PR in a repo that requires no review now waits for an approval of its head, unless the repo is on a merge-without-review list.
- Ship doesn't work in a repo with no CI: the gate needs a passing check. `gh pr merge --auto` merged there. The PR's chip says to merge it on GitHub.
- Hold is known only to the Crow that owns the session. A reviewer on another one may still add `ci:full`, which starts one suite before the owner takes the label off.
- crowd can't tell which person, or which agent, used the GitHub account that changed a label. An agent that adds `crow:merge` with `gh` reads as the operator choosing Ship. The merge gate, which still needs an approval, is what stands behind that.
- After an older build has run on the store, Ask me can come back as Hold. That is the safe side.

## Amendment, 2026-12-27: no label while the PR has `ci:full`

A repo with a label-gated suite runs it again for any label event. Mirroring Ship onto a PR that already had `ci:full` therefore threw away a suite that had passed or was running. On corveil/corveil it happened to 11 of the 19 PRs merged in the 18 hours after the same problem was fixed for `crow:reviewing` (crow#1975), and 9 of the 11 were already green on that commit.

- crowd doesn't add `crow:merge` while the PR has `ci:full`, and adds it if `ci:full` comes off. The stored setting ships the PR; the rest of the merge gate is unchanged.
- That holds only while crowd has never seen the label on the PR. Once seen, a missing label was taken off by a person, and that still means Ask me.
- Cost: such a PR shows Ship only in Crow. Nobody can call the merge off on GitHub by removing the label, and another Crow can't see it.
- Taking the label off isn't put off, though it runs the suite again. A leftover label could have another Crow merge the PR. It happened once in two weeks. Hold takes `ci:full` off first, so it starts no suite.
- Not chosen: having the workflow reuse a green result when another label changes. Its required check would have to post a result for a suite that didn't run, which corveil's ADR 0082 rules out, and the PR would still wait for a runner.

## Alternatives considered

- **Keep the label as the only state.** It has two values, not three, and any agent with `gh` writes it.
- **Keep GitHub auto-merge for Ship where the repo allows it.** Faster by a poll, but GitHub's rules would decide the merge, so "Ship" would mean something different in each repo.
- **Make Hold the default.** Safe, but an approved PR would go on waiting with nobody asked.

## References

- Ticket: [crow#1977](https://github.com/corveil/crow/issues/1977), part of epic [crow#1970](https://github.com/corveil/crow/issues/1970)
- Related ADRs: [0039](./0039-a-thread-needs-no-ticket.md), [0040](./0040-judgment-in-skills-mechanics-in-crowd.md)
- Docs: [the merge setting](../automation.md#the-merge-setting)
- Code: `Packages/CrowCore/Sources/CrowCore/Models/SessionAutonomy.swift`, `Packages/CrowCore/Sources/CrowCore/Models/MergeSettingMigration.swift`, `Packages/CrowEngine/Sources/CrowEngine/AutoMergeController+MergeSetting.swift`, `Packages/CrowEngine/Sources/CrowEngine/MergeGate.swift`
