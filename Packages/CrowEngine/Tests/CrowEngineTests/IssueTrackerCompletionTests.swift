import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

@Suite("IssueTracker completion decisions")
struct IssueTrackerCompletionTests {

    // MARK: - Fixtures

    private func makeSession(
        id: UUID = UUID(),
        name: String = "session",
        status: SessionStatus = .active,
        kind: SessionKind = .work,
        ticketURL: String? = nil,
        provider: Provider? = .github,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        locked: Bool = false
    ) -> Session {
        Session(
            id: id,
            name: name,
            status: status,
            kind: kind,
            ticketURL: ticketURL,
            provider: provider,
            createdAt: createdAt,
            updatedAt: updatedAt,
            locked: locked
        )
    }

    private func makeReviewRequest(
        url: String,
        viewerLastReviewedAt: Date? = nil,
        headRefOid: String? = nil
    ) -> ReviewRequest {
        ReviewRequest(
            id: "github:foo/bar#9",
            prNumber: 9,
            title: "title",
            url: url,
            repo: "foo/bar",
            author: "alice",
            headBranch: "feature",
            baseBranch: "main",
            headRefOid: headRefOid,
            viewerLastReviewedAt: viewerLastReviewedAt
        )
    }

    private func prLink(sessionID: UUID, url: String) -> SessionLink {
        SessionLink(sessionID: sessionID, label: "PR", url: url, linkType: .pr)
    }

    private func ticketLink(sessionID: UUID, url: String) -> SessionLink {
        SessionLink(sessionID: sessionID, label: "Issue", url: url, linkType: .ticket)
    }

    private func makeViewerPR(
        url: String,
        state: String,
        number: Int = 1,
        viewerLastReviewedAt: Date? = nil
    ) -> IssueTracker.ViewerPR {
        IssueTracker.ViewerPR(
            number: number,
            url: url,
            state: state,
            mergeable: "UNKNOWN",
            mergeStateStatus: "UNKNOWN",
            reviewDecision: "",
            isDraft: false,
            headRefName: "",
            headRefOid: "",
            baseRefName: "",
            repoNameWithOwner: "",
            labels: [],
            linkedIssueReferences: [],
            checksState: "",
            failedCheckNames: [],
            latestReviewStates: [],
            viewerLastReviewedAt: viewerLastReviewedAt
        )
    }

    // MARK: - Floor guard (the crow#181 regression)

    @Test
    func emptyOpenIssuesWithCandidatesTriggersFloorGuard() {
        // The bug: a degraded consolidated-GraphQL response produced an
        // empty openIssues list. Every candidate session with a ticket URL
        // fell through the "absence == done" branches and was marked
        // completed. With the guard, we must refuse to complete anything.
        let session = makeSession(
            name: "citadel-134-sensor-framework",
            ticketURL: "https://github.com/foo/citadel/issues/134"
        )
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [:],
            openIssueURLs: [],
            closedIssueURLs: [],
            prsByURL: [:],
            prDataComplete: true
        )
        #expect(result.floorGuardTriggered == true)
        #expect(result.completions.isEmpty)
    }

    @Test
    func floorGuardDoesNotFireWhenNoCandidatesHaveTickets() {
        // If no candidate sessions have ticket URLs *or* ticket links, an
        // empty openIssues set is just a user with no assigned issues — not
        // a partial fetch (CROW-1244: a ticket *link* now counts as a ticket).
        let session = makeSession(ticketURL: nil)
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [:],
            openIssueURLs: [],
            closedIssueURLs: [],
            prsByURL: [:],
            prDataComplete: true
        )
        #expect(result.floorGuardTriggered == false)
        #expect(result.completions.isEmpty)
    }

    @Test
    func floorGuardFiresWhenCandidatesHaveTicketLinksButNoTicketURL() {
        let session = makeSession(ticketURL: nil)
        let ticketURL = "https://github.com/foo/bar/issues/1"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [ticketLink(sessionID: session.id, url: ticketURL)]],
            openIssueURLs: [],
            closedIssueURLs: [],
            prsByURL: [:],
            prDataComplete: true
        )
        #expect(result.floorGuardTriggered == true)
        #expect(result.completions.isEmpty)
    }

    // MARK: - Positive-evidence rules

    @Test
    func mergedPRCompletes() {
        let session = makeSession(ticketURL: "https://github.com/foo/bar/issues/1")
        let prURL = "https://github.com/foo/bar/pull/2"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [prLink(sessionID: session.id, url: prURL)]],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: [],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "MERGED")],
            prDataComplete: true
        )
        #expect(result.floorGuardTriggered == false)
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "PR merged")
        ])
    }

    @Test
    func closedPRCompletes() {
        let session = makeSession(ticketURL: "https://github.com/foo/bar/issues/1")
        let prURL = "https://github.com/foo/bar/pull/2"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [prLink(sessionID: session.id, url: prURL)]],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: [],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "CLOSED")],
            prDataComplete: true
        )
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "PR closed")
        ])
    }

    @Test
    func openPRHoldsOff() {
        let session = makeSession(ticketURL: "https://github.com/foo/bar/issues/1")
        let prURL = "https://github.com/foo/bar/pull/2"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [prLink(sessionID: session.id, url: prURL)]],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: [],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "OPEN")],
            prDataComplete: true
        )
        #expect(result.completions.isEmpty)
    }

    @Test
    func partialStalePRFetchDoesNotComplete() {
        // prDataComplete == false means the stale-PR follow-up errored.
        // A PR-linked session must not be completed — we don't have trust
        // in the PR state, even for MERGED/CLOSED records that happen to
        // appear (they may be stale from a prior cycle, but conservatively
        // we refuse to act on this cycle's incomplete data).
        let session = makeSession(ticketURL: "https://github.com/foo/bar/issues/1")
        let prURL = "https://github.com/foo/bar/pull/2"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [prLink(sessionID: session.id, url: prURL)]],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: [],
            prsByURL: [:],
            prDataComplete: false
        )
        #expect(result.completions.isEmpty)
    }

    @Test
    func prMissingFromPayloadDoesNotComplete() {
        // Even with prDataComplete == true, a PR that's simply absent from
        // the payload (deleted, no access, or the viewer lost visibility)
        // is not positive evidence of closure. The old code treated this
        // as "PR no longer open, marking completed" — removed.
        let session = makeSession(ticketURL: "https://github.com/foo/bar/issues/1")
        let prURL = "https://github.com/foo/bar/pull/2"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [prLink(sessionID: session.id, url: prURL)]],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: [],
            prsByURL: [:],
            prDataComplete: true
        )
        #expect(result.completions.isEmpty)
    }

    @Test
    func issueOnlyCompletesViaClosedIssueURL() {
        let ticketURL = "https://github.com/foo/bar/issues/1"
        let session = makeSession(ticketURL: ticketURL)
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [:],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: [ticketURL],
            prsByURL: [:],
            prDataComplete: true
        )
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "issue closed")
        ])
    }

    @Test
    func issueOnlyStaysActiveWhenMissingFromBothSets() {
        // This is the primary bug scenario: the issue isn't in openIssues
        // but also isn't in the recent closed set (either because the
        // fetch was partial, or the closure is older than 24h). Under the
        // old code, this session would be marked completed; now it must
        // stay active.
        let session = makeSession(
            name: "citadel-98-cost-tracking-pricing",
            ticketURL: "https://github.com/foo/citadel/issues/98"
        )
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [:],
            openIssueURLs: ["https://github.com/foo/citadel/issues/other"],
            closedIssueURLs: [],
            prsByURL: [:],
            prDataComplete: true
        )
        #expect(result.floorGuardTriggered == false)
        #expect(result.completions.isEmpty)
    }

    @Test
    func sessionStillInOpenIssuesIsSkipped() {
        let ticketURL = "https://github.com/foo/bar/issues/1"
        let session = makeSession(ticketURL: ticketURL)
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [:],
            openIssueURLs: [ticketURL],
            closedIssueURLs: [ticketURL],
            prsByURL: [:],
            prDataComplete: true
        )
        // Still open trumps closed — a session whose ticket is in the open
        // set must not be completed regardless of other payload contents.
        #expect(result.completions.isEmpty)
    }

    @Test
    func mergedPRCompletesWhenTicketIsOnlyALink() {
        // CROW-1244: work-session auto-complete used to require `ticketURL`
        // (`set-ticket`). A session whose ticket is only an `add-link --type
        // ticket` row — with a MERGED PR — stayed Active forever. Do not
        // require a Claude Code terminal as extra evidence.
        let session = makeSession(ticketURL: nil)
        let ticketURL = "https://github.com/foo/bar/issues/1"
        let prURL = "https://github.com/foo/bar/pull/2"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [
                ticketLink(sessionID: session.id, url: ticketURL),
                prLink(sessionID: session.id, url: prURL),
            ]],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: [ticketURL],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "MERGED")],
            prDataComplete: true
        )
        #expect(result.floorGuardTriggered == false)
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "PR merged")
        ])
    }

    @Test
    func issueOnlyCompletesViaClosedIssueURLWhenTicketIsOnlyALink() {
        let ticketURL = "https://github.com/foo/bar/issues/1"
        let session = makeSession(ticketURL: nil)
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [ticketLink(sessionID: session.id, url: ticketURL)]],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: [ticketURL],
            prsByURL: [:],
            prDataComplete: true
        )
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "issue closed")
        ])
    }

    @Test
    func sessionStillInOpenIssuesViaTicketLinkIsSkipped() {
        let ticketURL = "https://github.com/foo/bar/issues/1"
        let session = makeSession(ticketURL: nil)
        let prURL = "https://github.com/foo/bar/pull/2"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [
                ticketLink(sessionID: session.id, url: ticketURL),
                prLink(sessionID: session.id, url: prURL),
            ]],
            openIssueURLs: [ticketURL],
            closedIssueURLs: [],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "MERGED")],
            prDataComplete: true
        )
        #expect(result.completions.isEmpty)
    }

    // MARK: - PR-only sessions (#1815)

    // A session with a `pr` link and no ticket used to be skipped outright:
    // the PR check only ran inside the ticketed loop, so it stayed Active
    // after its PR merged.

    private func decidePROnly(
        state: String?,
        prDataComplete: Bool = true,
        kind: SessionKind = .work,
        openIssueURLs: Set<String> = ["https://github.com/foo/bar/issues/other"]
    ) -> (session: Session, result: SessionCompletionController.CompletionResult) {
        let session = makeSession(kind: kind, ticketURL: nil)
        let prURL = "https://github.com/foo/bar/pull/2"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [prLink(sessionID: session.id, url: prURL)]],
            openIssueURLs: openIssueURLs,
            closedIssueURLs: [],
            prsByURL: state.map { [prURL: makeViewerPR(url: prURL, state: $0)] } ?? [:],
            prDataComplete: prDataComplete
        )
        return (session, result)
    }

    @Test
    func prOnlySessionCompletesWhenPRMerges() {
        let (session, result) = decidePROnly(state: "MERGED")
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "PR merged")
        ])
    }

    @Test
    func prOnlySessionCompletesWhenPRCloses() {
        let (session, result) = decidePROnly(state: "CLOSED")
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "PR closed")
        ])
    }

    @Test
    func prOnlySessionStaysOpenWhilePRIsOpen() {
        #expect(decidePROnly(state: "OPEN").result.completions.isEmpty)
    }

    @Test
    func prOnlySessionStaysOpenWhenPRDataIsIncomplete() {
        // A MERGED record from a degraded cycle is not trusted, exactly as
        // for a ticketed session.
        #expect(decidePROnly(state: "MERGED", prDataComplete: false).result.completions.isEmpty)
    }

    @Test
    func prOnlySessionStaysOpenWhenPRIsMissingFromPayload() {
        #expect(decidePROnly(state: nil).result.completions.isEmpty)
    }

    @Test
    func prOnlyJobSessionCompletesWhenPRMerges() {
        let (session, result) = decidePROnly(state: "MERGED", kind: .job)
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "PR merged")
        ])
    }

    @Test
    func prOnlyReviewSessionIsLeftToReviewRules() {
        // Review sessions are PR-only by nature; `decideReviewCompletions`
        // completes them, with its own rules.
        #expect(decidePROnly(state: "MERGED", kind: .review).result.completions.isEmpty)
    }

    @Test
    func prOnlySessionsDoNotTripFloorGuard() {
        // A user with no open assigned issues is not a partial fetch when
        // every candidate is PR-only.
        let (session, result) = decidePROnly(state: "MERGED", openIssueURLs: [])
        #expect(result.floorGuardTriggered == false)
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "PR merged")
        ])
    }

    @Test
    func floorGuardHoldsTicketedSessionsButNotPROnly() {
        // The guard reads the open-issue set, which says nothing about PR
        // data: it holds back the ticketed session, and the PR-only session
        // still completes on its MERGED PR.
        let ticketed = makeSession(ticketURL: "https://github.com/foo/bar/issues/1")
        let ticketedPR = "https://github.com/foo/bar/pull/2"
        let prOnly = makeSession(ticketURL: nil)
        let prOnlyPR = "https://github.com/foo/bar/pull/3"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [ticketed, prOnly],
            linksBySessionID: [
                ticketed.id: [prLink(sessionID: ticketed.id, url: ticketedPR)],
                prOnly.id: [prLink(sessionID: prOnly.id, url: prOnlyPR)],
            ],
            openIssueURLs: [],
            closedIssueURLs: [],
            prsByURL: [
                ticketedPR: makeViewerPR(url: ticketedPR, state: "MERGED"),
                prOnlyPR: makeViewerPR(url: prOnlyPR, state: "MERGED"),
            ],
            prDataComplete: true
        )
        #expect(result.floorGuardTriggered == true)
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: prOnly.id, reason: "PR merged")
        ])
    }

    @Test
    func sessionWithNeitherTicketNorPRStaysOpen() {
        // Unchanged by #1815; completing these is the settle ticket's job.
        let session = makeSession(ticketURL: nil)
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [session],
            linksBySessionID: [session.id: [
                SessionLink(sessionID: session.id, label: "Docs", url: "https://example.com", linkType: .custom)
            ]],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: ["https://github.com/foo/bar/issues/1"],
            prsByURL: [:],
            prDataComplete: true
        )
        #expect(result.floorGuardTriggered == false)
        #expect(result.completions.isEmpty)
    }

    @Test @MainActor
    func adapterCompletesPROnlySessionWhileFloorGuardHoldsTicketed() {
        // The adapter used to return as soon as the guard fired.
        let state = AppState()
        let ticketed = makeSession(name: "ticketed", ticketURL: "https://github.com/foo/bar/issues/1")
        let prOnly = makeSession(name: "pr-only", ticketURL: nil)
        let prURL = "https://github.com/foo/bar/pull/3"
        state.sessions = [ticketed, prOnly]
        state.links[prOnly.id] = [prLink(sessionID: prOnly.id, url: prURL)]
        final class Completed { var ids: [UUID] = [] }
        let completed = Completed()
        state.onCompleteSession = { completed.ids.append($0) }
        let tracker = IssueTracker(
            appState: state,
            providerManager: ProviderManager(),
            store: JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-pr-only-\(UUID().uuidString)")))

        tracker.completion.autoCompleteFinishedSessions(
            openIssues: [],
            closedIssueURLs: ["https://github.com/foo/bar/issues/1"],
            viewerPRs: [makeViewerPR(url: prURL, state: "MERGED")],
            prDataComplete: true
        )

        #expect(completed.ids == [prOnly.id])
    }

    // MARK: - Live children hold a parent open (crow#1830)

    // A parent whose own evidence would complete it stays open while any of
    // its children is live (not completed, not archived), and completes on
    // the first cycle after its last child finishes.

    private func makeChild(of parent: Session, status: SessionStatus, name: String = "child") -> Session {
        Session(name: name, status: status, kind: .work, provider: .github, parentSessionID: parent.id)
    }

    private func decideParent(
        children: [Session]?,
        ticketURL: String? = nil,
        prState: String? = "MERGED",
        closedIssueURLs: Set<String> = []
    ) -> (parent: Session, result: SessionCompletionController.CompletionResult) {
        let parent = makeSession(name: "parent", ticketURL: ticketURL)
        let prURL = "https://github.com/foo/bar/pull/2"
        let links = prState == nil ? [] : [prLink(sessionID: parent.id, url: prURL)]
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [parent],
            linksBySessionID: [parent.id: links],
            openIssueURLs: ["https://github.com/foo/bar/issues/other"],
            closedIssueURLs: closedIssueURLs,
            prsByURL: prState.map { [prURL: makeViewerPR(url: prURL, state: $0)] } ?? [:],
            prDataComplete: true,
            childrenByParentID: children.map { [parent.id: $0] } ?? [:]
        )
        return (parent, result)
    }

    @Test
    func mergedParentWithOpenChildIsHeld() {
        let child = Session(name: "child", status: .active, kind: .work)
        let (parent, result) = decideParent(children: [child])
        #expect(result.completions.isEmpty)
        #expect(result.held == [
            SessionCompletionController.HeldCompletion(sessionID: parent.id, reason: "PR merged", liveChildren: 1)
        ])
    }

    @Test
    func mergedParentCompletesOnceItsChildCompletes() {
        let child = Session(name: "child", status: .completed, kind: .work)
        let (parent, result) = decideParent(children: [child])
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: parent.id, reason: "PR merged")
        ])
        #expect(result.held.isEmpty)
    }

    @Test
    func archivedChildReleasesTheHold() {
        let children = [
            Session(name: "done", status: .completed, kind: .work),
            Session(name: "shelved", status: .archived, kind: .work),
        ]
        let (parent, result) = decideParent(children: children)
        #expect(result.completions.map(\.sessionID) == [parent.id])
    }

    @Test
    func parentWithNoChildrenIsUnchanged() {
        // No entry (a session with no children) and an empty list both complete it as before.
        for children in [nil, [Session]()] {
            let (parent, result) = decideParent(children: children)
            #expect(result.completions == [
                IssueTracker.CompletionDecision(sessionID: parent.id, reason: "PR merged")
            ])
            #expect(result.held.isEmpty)
        }
    }

    @Test
    func pausedAndInReviewChildrenAreLive() {
        let children = [
            Session(name: "paused", status: .paused, kind: .work),
            Session(name: "in-review", status: .inReview, kind: .work),
            Session(name: "done", status: .completed, kind: .work),
        ]
        let (_, result) = decideParent(children: children)
        #expect(result.completions.isEmpty)
        #expect(result.held.map(\.liveChildren) == [2])
    }

    /// A Manager never completes by itself, so a session that handed work to
    /// one isn't held for it (review of crow#1986).
    @Test
    func aManagerChildDoesNotHoldItsParent() {
        let manager = Session(name: "handoff", status: .active, kind: .manager)
        let (parent, result) = decideParent(children: [manager])
        #expect(result.completions == [
            IssueTracker.CompletionDecision(sessionID: parent.id, reason: "PR merged")
        ])
        #expect(result.held.isEmpty)
        // A work child next to it still does, and is the only one counted.
        let both = decideParent(children: [manager, Session(name: "child", status: .active, kind: .work)])
        #expect(both.result.completions.isEmpty)
        #expect(both.result.held.map(\.liveChildren) == [1])
    }

    @Test
    func closedPRParentIsHeld() {
        let (parent, result) = decideParent(
            children: [Session(name: "child", status: .active, kind: .work)], prState: "CLOSED")
        #expect(result.completions.isEmpty)
        #expect(result.held.map(\.sessionID) == [parent.id])
        #expect(result.held.map(\.reason) == ["PR closed"])
    }

    @Test
    func closedTicketParentIsHeld() {
        let ticket = "https://github.com/foo/bar/issues/1"
        let live = decideParent(
            children: [Session(name: "child", status: .active, kind: .work)],
            ticketURL: ticket, prState: nil, closedIssueURLs: [ticket])
        #expect(live.result.completions.isEmpty)
        #expect(live.result.held.map(\.reason) == ["issue closed"])
        let finished = decideParent(
            children: [Session(name: "child", status: .completed, kind: .work)],
            ticketURL: ticket, prState: nil, closedIssueURLs: [ticket])
        #expect(finished.result.completions.map(\.reason) == ["issue closed"])
    }

    @Test
    func openParentWithLiveChildIsNeitherHeldNorCompleted() {
        // The hold only ever stands between evidence and a completion.
        let (_, result) = decideParent(
            children: [Session(name: "child", status: .active, kind: .work)], prState: "OPEN")
        #expect(result.completions.isEmpty)
        #expect(result.held.isEmpty)
    }

    @Test
    func aChildStillCompletesOnItsOwnPRWhileItsParentIsLive() {
        let parent = makeSession(name: "parent", ticketURL: nil)
        let child = makeChild(of: parent, status: .active)
        let prURL = "https://github.com/foo/bar/pull/7"
        let result = IssueTracker.decideSessionCompletions(
            candidateSessions: [parent, child],
            linksBySessionID: [child.id: [prLink(sessionID: child.id, url: prURL)]],
            openIssueURLs: [],
            closedIssueURLs: [],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "MERGED")],
            prDataComplete: true,
            childrenByParentID: SessionChildren.byParent([parent, child])
        )
        #expect(result.completions == [IssueTracker.CompletionDecision(sessionID: child.id, reason: "PR merged")])
        #expect(result.held.isEmpty)
    }

    @Test @MainActor
    func adapterHoldsAParentWhileAChildIsLive() throws {
        let state = AppState()
        let parent = makeSession(name: "parent", ticketURL: nil)
        let child = makeChild(of: parent, status: .active)
        let prURL = "https://github.com/foo/bar/pull/3"
        state.sessions = [parent, child]
        state.links[parent.id] = [prLink(sessionID: parent.id, url: prURL)]
        final class Completed { var ids: [UUID] = [] }
        let completed = Completed()
        state.onCompleteSession = { completed.ids.append($0) }
        let tracker = IssueTracker(
            appState: state,
            providerManager: ProviderManager(),
            store: JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-children-hold-\(UUID().uuidString)")))
        func poll() {
            tracker.completion.autoCompleteFinishedSessions(
                openIssues: [],
                closedIssueURLs: [],
                viewerPRs: [makeViewerPR(url: prURL, state: "MERGED")],
                prDataComplete: true)
        }

        poll()
        #expect(completed.ids.isEmpty, "held while its child is live")
        poll()
        #expect(completed.ids.isEmpty, "and on the next poll")

        // The child completes: the next poll completes the parent.
        state.sessions[1].status = .completed
        poll()
        #expect(completed.ids == [parent.id])
    }

    @Test @MainActor
    func adapterCompletesAParentWhoseOnlyLiveChildIsAManager() throws {
        let state = AppState()
        let parent = makeSession(name: "parent", ticketURL: nil)
        let manager = Session(name: "handoff", status: .active, kind: .manager, parentSessionID: parent.id)
        let prURL = "https://github.com/foo/bar/pull/3"
        state.sessions = [parent, manager]
        state.links[parent.id] = [prLink(sessionID: parent.id, url: prURL)]
        final class Completed { var ids: [UUID] = [] }
        let completed = Completed()
        state.onCompleteSession = { completed.ids.append($0) }
        let tracker = IssueTracker(
            appState: state,
            providerManager: ProviderManager(),
            store: JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-manager-child-\(UUID().uuidString)")))
        tracker.completion.autoCompleteFinishedSessions(
            openIssues: [],
            closedIssueURLs: [],
            viewerPRs: [makeViewerPR(url: prURL, state: "MERGED")],
            prDataComplete: true)
        #expect(completed.ids == [parent.id], "the Manager stays open; the parent doesn't wait for it")
    }

    // MARK: Released after the closed-issue window (review of crow#1830)

    // `closedIssueURLs` holds only issues closed since yesterday, and a hold
    // can outlast that. The ticket a hold was decided on stays evidence, and a
    // ticket-only parent's ticket that has left the search is read directly.

    private func lookUp(
        parent: Session,
        children: [Session]?,
        links: [SessionLink] = [],
        openIssueURLs: Set<String> = ["https://github.com/foo/bar/issues/other"],
        closedIssueURLs: Set<String> = []
    ) -> Set<String> {
        SessionCompletionController.issueURLsToLookUp(
            candidateSessions: [parent],
            linksBySessionID: [parent.id: links],
            openIssueURLs: openIssueURLs,
            closedIssueURLs: closedIssueURLs,
            childrenByParentID: children.map { [parent.id: $0] } ?? [:])
    }

    @Test
    func aReleasedTicketParentPastTheClosedWindowHasItsTicketRead() {
        let ticket = "https://github.com/foo/bar/issues/1"
        let finished = [Session(name: "child", status: .completed, kind: .work)]
        // The decider alone can't complete it: its evidence is gone.
        let decided = decideParent(children: finished, ticketURL: ticket, prState: nil, closedIssueURLs: [])
        #expect(decided.result.completions.isEmpty)
        #expect(decided.result.held.isEmpty)
        // So its ticket is read.
        #expect(lookUp(parent: decided.parent, children: finished) == [ticket])
    }

    @Test
    func aTicketIsReadOnlyForATicketOnlyParentWithChildren() {
        let ticket = "https://github.com/foo/bar/issues/1"
        let parent = makeSession(name: "parent", ticketURL: ticket)
        let finished = [Session(name: "child", status: .completed, kind: .work)]
        let live = [Session(name: "child", status: .inReview, kind: .work)]
        #expect(lookUp(parent: parent, children: live) == [ticket],
                "read while held, so the evidence is in hand before the last child goes")
        #expect(lookUp(parent: parent, children: nil).isEmpty, "no children")
        #expect(lookUp(parent: parent, children: []).isEmpty)
        #expect(lookUp(parent: parent, children: finished, closedIssueURLs: [ticket]).isEmpty, "the search has it")
        #expect(lookUp(parent: parent, children: finished, openIssueURLs: [ticket]).isEmpty, "open")
        #expect(lookUp(parent: parent, children: finished, openIssueURLs: []).isEmpty, "the floor guard")
        #expect(lookUp(parent: parent, children: finished,
                       links: [prLink(sessionID: parent.id, url: "https://github.com/foo/bar/pull/2")]).isEmpty,
                "a PR's own state is read every poll")
        let jira = makeSession(name: "jira", ticketURL: "https://acme.atlassian.net/browse/AB-1", provider: .jira)
        #expect(lookUp(parent: jira, children: finished).isEmpty, "GitHub tickets only, as the decider")
    }

    /// A ticket-only parent with one child, on a tracker whose ticket reads
    /// answer `closed` and are recorded.
    @MainActor
    private final class TicketParentFixture {
        let ticket = "https://github.com/foo/bar/issues/1"
        let state = AppState()
        let parent: Session
        let tracker: IssueTracker
        var completed: [UUID] = []
        var reads: [[String]] = []
        // Open, but not this parent's ticket: keeps the floor guard off.
        let other = AssignedIssue(id: "other", number: 9, title: "other", state: "open",
                                  url: "https://github.com/foo/bar/issues/9", repo: "foo/bar", provider: .github)

        init(child status: SessionStatus) throws {
            parent = Session(name: "parent", ticketURL: ticket, provider: .github)
            state.sessions = [parent, Session(name: "child", status: status, provider: .github, parentSessionID: parent.id)]
            tracker = IssueTracker(
                appState: state,
                providerManager: ProviderManager(),
                store: JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("crow-children-window-\(UUID().uuidString)")))
            state.onCompleteSession = { [unowned self] in self.completed.append($0) }
            let ticket = ticket
            tracker.completion.issueStateLookup = { [unowned self] urls in
                self.reads.append(urls)
                return [ticket: "closed"]
            }
        }

        func poll(closed: Set<String>) async {
            tracker.completion.autoCompleteFinishedSessions(
                openIssues: [other], closedIssueURLs: closed, viewerPRs: [], prDataComplete: true)
            await tracker.completion.issueLookup?.value
        }
    }

    @Test @MainActor
    func adapterCompletesAHeldTicketParentAfterItsTicketLeftTheClosedWindow() async throws {
        let f = try TicketParentFixture(child: .active)
        // Monday: the ticket closes while the child is live.
        await f.poll(closed: [f.ticket])
        #expect(f.completed.isEmpty, "held")
        // Thursday: the child completes, and the search no longer has the ticket.
        f.state.sessions[1].status = .completed
        await f.poll(closed: [])
        #expect(f.completed == [f.parent.id], "the evidence it was held on still counts")
        #expect(f.reads.isEmpty, "seen closed, so never read")
    }

    /// The last child is deleted after the ticket left the search (re-review of
    /// crow#1830): no finished child is listed, and the parent still completes
    /// on the evidence it was held on.
    @Test @MainActor
    func aHeldTicketParentCompletesWhenItsLastChildIsDeleted() async throws {
        let deleted = try TicketParentFixture(child: .active)
        await deleted.poll(closed: [deleted.ticket])
        #expect(deleted.completed.isEmpty, "held")
        deleted.state.sessions.removeLast()
        await deleted.poll(closed: [])
        #expect(deleted.completed == [deleted.parent.id])
    }

    /// A hold that began before crowd did: its ticket is read while the child
    /// is live, so deleting the child later still completes the parent.
    @Test @MainActor
    func afterARestartTheTicketIsReadWhileTheChildIsLive() async throws {
        let f = try TicketParentFixture(child: .active)
        await f.poll(closed: [])
        #expect(f.reads == [[f.ticket]])
        #expect(f.completed.isEmpty)
        await f.poll(closed: [])
        #expect(f.completed.isEmpty, "held on what the read found")
        f.state.sessions.removeLast()
        await f.poll(closed: [])
        #expect(f.completed == [f.parent.id])
        #expect(f.reads.count == 1)
    }

    @Test @MainActor
    func anOpenTicketIsReadOncePerInterval() async throws {
        let ticket = "https://github.com/foo/bar/issues/1"
        let state = AppState()
        let parent = makeSession(name: "parent", ticketURL: ticket)
        state.sessions = [parent, makeChild(of: parent, status: .completed)]
        final class Record { var completed: [UUID] = []; var reads = 0 }
        let record = Record()
        state.onCompleteSession = { record.completed.append($0) }
        let tracker = IssueTracker(
            appState: state,
            providerManager: ProviderManager(),
            store: JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-children-reread-\(UUID().uuidString)")))
        tracker.completion.issueStateLookup = { urls in
            record.reads += 1
            return [ticket: "open"]
        }
        // Open, but not assigned to the viewer: in neither set.
        let other = AssignedIssue(id: "other", number: 9, title: "other", state: "open",
                                  url: "https://github.com/foo/bar/issues/9", repo: "foo/bar", provider: .github)
        let t0 = Date()
        func poll(at now: Date) async {
            tracker.completion.autoCompleteFinishedSessions(
                openIssues: [other], closedIssueURLs: [], viewerPRs: [], prDataComplete: true, now: now)
            await tracker.completion.issueLookup?.value
        }

        await poll(at: t0)
        await poll(at: t0.addingTimeInterval(60))
        #expect(record.reads == 1, "not again on the next poll")
        await poll(at: t0.addingTimeInterval(SessionCompletionController.issueLookupInterval + 1))
        #expect(record.reads == 2)
        #expect(record.completed.isEmpty, "an open ticket completes nothing")
    }

    // MARK: - Review completion

    @Test
    func reviewPRMergedCompletes() {
        let reviewSession = makeSession(
            kind: .review,
            ticketURL: nil
        )
        let prURL = "https://github.com/foo/bar/pull/9"
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "MERGED")],
            reviewRequestsByPRURL: [:],
            prDataComplete: true
        )
        #expect(decisions == [
            IssueTracker.CompletionDecision(sessionID: reviewSession.id, reason: "PR merged")
        ])
    }

    @Test
    func reviewStillInOpenReviewQueueIsSkipped() {
        let reviewSession = makeSession(kind: .review)
        let prURL = "https://github.com/foo/bar/pull/9"
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [prURL],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "MERGED")],
            reviewRequestsByPRURL: [:],
            prDataComplete: true
        )
        #expect(decisions.isEmpty)
    }

    @Test
    func reviewDoesNotCompleteWhenPRDataIncomplete() {
        let reviewSession = makeSession(kind: .review)
        let prURL = "https://github.com/foo/bar/pull/9"
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [],
            prsByURL: [prURL: makeViewerPR(url: prURL, state: "MERGED")],
            reviewRequestsByPRURL: [:],
            prDataComplete: false
        )
        #expect(decisions.isEmpty)
    }

    @Test
    func reviewMissingFromPayloadDoesNotComplete() {
        // Old code: "PR no longer open for review, marking completed".
        // New rule: without a MERGED/CLOSED record in prsByURL, don't act.
        let reviewSession = makeSession(kind: .review)
        let prURL = "https://github.com/foo/bar/pull/9"
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [],
            prsByURL: [:],
            reviewRequestsByPRURL: [:],
            prDataComplete: true
        )
        #expect(decisions.isEmpty)
    }

    // MARK: - Viewer-submitted review completes session (CROW-290)

    @Test
    func reviewSubmittedAfterSessionStartCompletes() {
        // Reviewer has submitted a verdict (APPROVED) after the session was
        // created — close the session so a re-request lands as a fresh one.
        let createdAt = Date().addingTimeInterval(-3600)
        let reviewSession = makeSession(kind: .review, createdAt: createdAt)
        let prURL = "https://github.com/foo/bar/pull/9"
        let request = makeReviewRequest(url: prURL, viewerLastReviewedAt: Date())
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [prURL],
            prsByURL: [:],
            reviewRequestsByPRURL: [prURL: request],
            prDataComplete: true
        )
        #expect(decisions == [
            IssueTracker.CompletionDecision(sessionID: reviewSession.id, reason: "viewer submitted review")
        ])
    }

    @Test
    func reviewSubmittedBeforeSessionStartIgnored() {
        // Reviewer's last verdict predates this session — that was round 1,
        // round 2's session is what's active now. Don't complete it.
        let reviewedAt = Date().addingTimeInterval(-3600)
        let reviewSession = makeSession(kind: .review, createdAt: Date())
        let prURL = "https://github.com/foo/bar/pull/9"
        let request = makeReviewRequest(url: prURL, viewerLastReviewedAt: reviewedAt)
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [prURL],
            prsByURL: [:],
            reviewRequestsByPRURL: [prURL: request],
            prDataComplete: true
        )
        #expect(decisions.isEmpty)
    }

    @Test
    func reviewWithNoViewerVerdictIgnored() {
        // PR has reviews from other users, or only viewer COMMENTED reviews.
        // `viewerLastReviewedAt` is nil because the parser already filters
        // these out. Decision function should treat that as "not yet reviewed".
        let reviewSession = makeSession(kind: .review, createdAt: Date().addingTimeInterval(-3600))
        let prURL = "https://github.com/foo/bar/pull/9"
        let request = makeReviewRequest(url: prURL, viewerLastReviewedAt: nil)
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [prURL],
            prsByURL: [:],
            reviewRequestsByPRURL: [prURL: request],
            prDataComplete: true
        )
        #expect(decisions.isEmpty)
    }

    @Test
    func viewerReviewCompletesEvenUnderPartialFetch() {
        // The viewer-submitted signal only needs the ReviewRequest payload,
        // which is always live data. It must not be gated on prDataComplete
        // (that gate exists for the MERGED/CLOSED rule, which has to guard
        // against missing-PR-as-closed under partial fetches).
        let reviewSession = makeSession(kind: .review, createdAt: Date().addingTimeInterval(-3600))
        let prURL = "https://github.com/foo/bar/pull/9"
        let request = makeReviewRequest(url: prURL, viewerLastReviewedAt: Date())
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [prURL],
            prsByURL: [:],
            reviewRequestsByPRURL: [prURL: request],
            prDataComplete: false
        )
        #expect(decisions == [
            IssueTracker.CompletionDecision(sessionID: reviewSession.id, reason: "viewer submitted review")
        ])
    }

    // MARK: - Round closes from the PR, not the request search (CROW-945)

    @Test
    func viewerReviewFromPRCompletesWithoutAnyReviewRequest() {
        // THE regression test for CROW-945. GitHub clears the pending review
        // request the instant the viewer submits a review, so the PR leaves the
        // `review-requested:@me` search at exactly the moment the round should
        // close — `reviewRequestsByPRURL` is empty here for that reason, which
        // is the normal steady state, not an edge case. The verdict read off
        // the PR itself must still close the round; when it didn't, the session
        // stayed active forever and the board offered only "Go to Session".
        let reviewSession = makeSession(kind: .review, createdAt: Date().addingTimeInterval(-3600))
        let prURL = "https://github.com/foo/bar/pull/9"
        let pr = makeViewerPR(url: prURL, state: "OPEN", viewerLastReviewedAt: Date())
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [],
            prsByURL: [prURL: pr],
            reviewRequestsByPRURL: [:],
            prDataComplete: true
        )
        #expect(decisions == [
            IssueTracker.CompletionDecision(sessionID: reviewSession.id, reason: "viewer submitted review")
        ])
    }

    @Test
    func viewerReviewFromPRIsNotGatedOnPRDataComplete() {
        // The PR-sourced branch is presence-based, so a degraded cycle can only
        // ever make it silent (no entry -> nil -> no decision) — it can never
        // make it wrong. Gating it on `prDataComplete` would therefore buy no
        // safety and would make rounds stay open whenever an unrelated provider
        // errored, which is the over-conservatism CROW-945 was about.
        let reviewSession = makeSession(kind: .review, createdAt: Date().addingTimeInterval(-3600))
        let prURL = "https://github.com/foo/bar/pull/9"
        let pr = makeViewerPR(url: prURL, state: "OPEN", viewerLastReviewedAt: Date())
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [],
            prsByURL: [prURL: pr],
            reviewRequestsByPRURL: [:],
            prDataComplete: false
        )
        #expect(decisions.count == 1)
    }

    @Test
    func prPresentWithNoViewerVerdictDoesNotComplete() {
        // The counterpart to `reviewMissingFromPayloadDoesNotComplete`, which
        // covers *absence*. Now that the PR is a source for rule 1, its
        // *presence* with a nil timestamp must stay a non-decision: nil means
        // "not fetched" (GitLab, or a cycle where the viewer login was
        // unknown), never "the viewer declined to review".
        let reviewSession = makeSession(kind: .review, createdAt: Date().addingTimeInterval(-3600))
        let prURL = "https://github.com/foo/bar/pull/9"
        let pr = makeViewerPR(url: prURL, state: "OPEN", viewerLastReviewedAt: nil)
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [prURL],
            prsByURL: [prURL: pr],
            reviewRequestsByPRURL: [:],
            prDataComplete: true
        )
        #expect(decisions.isEmpty)
    }

    @Test
    func prReviewPredatingSessionDoesNotCompleteTheNewRound() {
        // Round 2's session must not be closed by round 1's verdict. This is
        // the failure mode the PR-sourced branch could introduce that the
        // search-sourced one could not: the search dropped the PR after a
        // review, whereas the PR keeps reporting that old verdict on every
        // poll, forever. Only the `> session.createdAt` compare stops a fresh
        // round being completed the moment it starts.
        let round1ReviewedAt = Date().addingTimeInterval(-7200)
        let round2 = makeSession(kind: .review, createdAt: Date().addingTimeInterval(-3600))
        let prURL = "https://github.com/foo/bar/pull/9"
        let pr = makeViewerPR(url: prURL, state: "OPEN", viewerLastReviewedAt: round1ReviewedAt)
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [round2],
            linksBySessionID: [round2.id: [prLink(sessionID: round2.id, url: prURL)]],
            openReviewPRURLs: [prURL],
            prsByURL: [prURL: pr],
            reviewRequestsByPRURL: [:],
            prDataComplete: true
        )
        #expect(decisions.isEmpty)
    }

    @Test
    func laterOfTheTwoViewerReviewSourcesWins() {
        // Both sources can be populated in the same cycle (the author
        // re-requested, so the PR is back in the search while the PR itself
        // still reports the verdict). Take the later timestamp rather than
        // preferring one source: a stale search row must not veto a fresh
        // verdict, nor the reverse.
        let sessionStart = Date().addingTimeInterval(-3600)
        let reviewSession = makeSession(kind: .review, createdAt: sessionStart)
        let prURL = "https://github.com/foo/bar/pull/9"
        // Search row predates the session (round 1); the PR carries round 2's.
        let request = makeReviewRequest(url: prURL, viewerLastReviewedAt: sessionStart.addingTimeInterval(-3600))
        let pr = makeViewerPR(url: prURL, state: "OPEN", viewerLastReviewedAt: Date())
        let decisions = IssueTracker.decideReviewCompletions(
            reviewSessions: [reviewSession],
            linksBySessionID: [reviewSession.id: [prLink(sessionID: reviewSession.id, url: prURL)]],
            openReviewPRURLs: [prURL],
            prsByURL: [prURL: pr],
            reviewRequestsByPRURL: [prURL: request],
            prDataComplete: true
        )
        #expect(decisions.count == 1)
    }

    // MARK: - Self-review verdict closes the round (CROW-1770)

    private static let selfReviewPRURL = "https://github.com/solo/tool/pull/7"
    private static let reviewedHead = "aaa1111"

    private func selfReviewSession(
        createdAt: Date = Date().addingTimeInterval(-3600),
        lastReviewedHeadSha: String? = IssueTrackerCompletionTests.reviewedHead,
        lastReRequestedHeadSha: String? = nil,
        reviewAuthor: String? = "me"
    ) -> Session {
        Session(
            name: "review-tool-7", kind: .review, provider: .github, createdAt: createdAt,
            lastReviewedHeadSha: lastReviewedHeadSha, lastReRequestedHeadSha: lastReRequestedHeadSha,
            reviewAuthor: reviewAuthor)
    }

    private func selfReviewedPR(
        state: SelfReviewState,
        head: String = IssueTrackerCompletionTests.reviewedHead,
        setAt: Date? = Date(),
        repo: String = "solo/tool"
    ) -> IssueTracker.ViewerPR {
        IssueTracker.ViewerPR(
            number: 7, url: Self.selfReviewPRURL, state: "OPEN", headRefOid: head,
            repoNameWithOwner: repo, selfReviewState: state, selfReviewAt: setAt)
    }

    /// `decideReviewCompletions` for one self-review session on an open PR,
    /// with `solo/*` opted in unless `optedIn` says otherwise, and the viewer
    /// `me` (the fixture session's author) unless `viewerLogin` says otherwise.
    private func decideSelfReview(
        _ session: Session, _ pr: IssueTracker.ViewerPR, optedIn: Bool = true, prDataComplete: Bool = true,
        viewerLogin: String = "me", requestedOfViewer: Bool = false
    ) -> [IssueTracker.CompletionDecision] {
        IssueTracker.decideReviewCompletions(
            reviewSessions: [session],
            linksBySessionID: [session.id: [prLink(sessionID: session.id, url: Self.selfReviewPRURL)]],
            openReviewPRURLs: requestedOfViewer ? [Self.selfReviewPRURL] : [],
            prsByURL: [Self.selfReviewPRURL: pr],
            reviewRequestsByPRURL: [:],
            prDataComplete: prDataComplete,
            selfReviews: { optedIn && ReviewBodyPost.selfReviewOptedIn(repoSlug: $0, patterns: ["solo/*"]) },
            viewerLogin: viewerLogin)
    }

    @Test
    func selfReviewVerdictOnReviewedHeadCompletesTheRound() {
        // THE regression test for CROW-1770. A self-review posts COMMENTED
        // (GitHub refuses the author's own verdict) plus `crow/review`, so
        // rule 1 never fires, and before rule 4 the round stayed open until
        // the PR merged: session active, `crow:reviewing` on, `completed_at`
        // null. Both verdicts close it.
        let session = selfReviewSession()
        #expect(decideSelfReview(session, selfReviewedPR(state: .passing)) == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "self-review verdict passing")
        ])
        #expect(decideSelfReview(session, selfReviewedPR(state: .failing)) == [
            IssueTracker.CompletionDecision(sessionID: session.id, reason: "self-review verdict failing")
        ])
    }

    @Test
    func selfReviewVerdictIsNotGatedOnPRDataComplete() {
        // Presence-based like rule 1: a degraded fetch reads `.missing`.
        #expect(decideSelfReview(selfReviewSession(), selfReviewedPR(state: .passing), prDataComplete: false).count == 1)
    }

    @Test
    func selfReviewPendingOrMissingLeavesTheRoundOpen() {
        // `pending` is the review still running; `missing` is no status on
        // this head (or not fetched).
        let session = selfReviewSession()
        #expect(decideSelfReview(session, selfReviewedPR(state: .pending)).isEmpty)
        #expect(decideSelfReview(session, selfReviewedPR(state: .missing, setAt: nil)).isEmpty)
    }

    @Test
    func commentedReviewOutsideSelfReviewReposLeavesTheRoundOpen() {
        // CROW-945 unchanged: outside `selfReviewRepos`, neither a COMMENTED
        // review (no `viewerLastReviewedAt`, since only verdicts count) nor a
        // `crow/review` status someone set closes the round.
        let session = selfReviewSession()
        #expect(decideSelfReview(session, selfReviewedPR(state: .passing), optedIn: false).isEmpty)
        #expect(decideSelfReview(session, selfReviewedPR(state: .passing, repo: "corveil/crow")).isEmpty)
        // And the defaults (no repo, no viewer) leave rule 4 off.
        let defaulted = IssueTracker.decideReviewCompletions(
            reviewSessions: [session],
            linksBySessionID: [session.id: [prLink(sessionID: session.id, url: Self.selfReviewPRURL)]],
            openReviewPRURLs: [],
            prsByURL: [Self.selfReviewPRURL: selfReviewedPR(state: .passing)],
            reviewRequestsByPRURL: [:],
            prDataComplete: true)
        #expect(defaulted.isEmpty)
    }

    @Test
    func pushAfterTheVerdictLeavesTheNewHeadToAFreshRound() {
        // A push moves the PR to a head this session never reviewed. Its
        // status, whatever it is, isn't this round's verdict: the session stays
        // for the kickoff's head-advance re-review to retire and replace.
        let session = selfReviewSession()
        #expect(decideSelfReview(session, selfReviewedPR(state: .missing, head: "bbb2222", setAt: nil)).isEmpty)
        #expect(decideSelfReview(session, selfReviewedPR(state: .passing, head: "bbb2222")).isEmpty)
        #expect(IssueTracker.reviewKickoffAction(
            reviewSessionID: session.id, headRefOid: "bbb2222",
            linkedSession: session, existingByPRSessionID: session.id) == .reReview(staleSessionID: session.id))
        // The fresh round on the new head closes on its own verdict.
        let round2 = selfReviewSession(lastReviewedHeadSha: "bbb2222")
        #expect(decideSelfReview(round2, selfReviewedPR(state: .passing, head: "bbb2222")).count == 1)
    }

    @Test
    func selfReviewVerdictOnTheInPlaceReReviewHeadCompletes() {
        // An in-place re-review keeps `lastReviewedHeadSha` on the first head
        // and records the head it reviewed as `lastReRequestedHeadSha`.
        let session = selfReviewSession(lastReRequestedHeadSha: "bbb2222")
        #expect(decideSelfReview(session, selfReviewedPR(state: .passing, head: "bbb2222")).count == 1)
    }

    @Test
    func selfReviewVerdictPredatingTheSessionDoesNotCloseTheNewRound() {
        // A new review of a head that already has a verdict (`crow start-review`
        // by hand) sees the old verdict until its agent sets `pending`. Like
        // rule 1's timestamp, only a status set after the session started
        // counts; an unknown time counts as not.
        let session = selfReviewSession()
        #expect(decideSelfReview(session, selfReviewedPR(
            state: .passing, setAt: session.createdAt.addingTimeInterval(-60))).isEmpty)
        #expect(decideSelfReview(session, selfReviewedPR(state: .passing, setAt: nil)).isEmpty)
    }

    @Test
    func anotherAuthorsCrowReviewDoesNotCloseYourRequestedReview() {
        // Review of #1771: an opted-in repo (`solo/*`) also holds other
        // people's PRs, and their Crow sets `crow/review` on them. A review
        // requested of you there closes on your own verdict (rule 1), never
        // on the author's self-review status.
        let theirs = selfReviewSession(reviewAuthor: "alice")
        #expect(decideSelfReview(theirs, selfReviewedPR(state: .passing)).isEmpty)
        #expect(decideSelfReview(theirs, selfReviewedPR(state: .failing)).isEmpty)
        // Still in your requested queue: GitHub is asking you for a review,
        // so it isn't your own PR, whatever the session recorded.
        #expect(decideSelfReview(selfReviewSession(), selfReviewedPR(state: .passing), requestedOfViewer: true).isEmpty)
    }

    @Test
    func unknownViewerOrAuthorClosesNothing() {
        // A degraded viewer fetch reports an empty login, and a legacy review
        // session has no recorded author: neither proves a self-review.
        #expect(decideSelfReview(selfReviewSession(), selfReviewedPR(state: .passing), viewerLogin: "").isEmpty)
        #expect(decideSelfReview(selfReviewSession(reviewAuthor: nil), selfReviewedPR(state: .passing)).isEmpty)
        // Logins compare case-insensitively, like GitHub's.
        #expect(decideSelfReview(selfReviewSession(reviewAuthor: "Me"), selfReviewedPR(state: .passing)).count == 1)
    }

    @Test
    func selfReviewRepoFallsBackToTheURLWhenTheRecordLacksIt() {
        #expect(decideSelfReview(selfReviewSession(), selfReviewedPR(state: .passing, repo: "")).count == 1)
    }

    // MARK: - Auto-Cleanup

    private func hoursAgo(_ hours: Double) -> Date {
        Date().addingTimeInterval(-hours * 3600)
    }

    @Test
    func completedSessionPastRetentionIsEligible() {
        let session = makeSession(status: .completed, updatedAt: hoursAgo(25))
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [session],
            retentionHours: 24
        )
        #expect(eligible == [session.id])
    }

    @Test
    func archivedSessionPastRetentionIsEligible() {
        let session = makeSession(status: .archived, updatedAt: hoursAgo(25))
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [session],
            retentionHours: 24
        )
        #expect(eligible == [session.id])
    }

    @Test
    func completedSessionWithinRetentionIsNotEligible() {
        let session = makeSession(status: .completed, updatedAt: hoursAgo(23))
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [session],
            retentionHours: 24
        )
        #expect(eligible.isEmpty)
    }

    @Test
    func activeSessionIsNeverEligible() {
        let session = makeSession(status: .active, updatedAt: hoursAgo(48))
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [session],
            retentionHours: 24
        )
        #expect(eligible.isEmpty)
    }

    @Test
    func pausedSessionIsNeverEligible() {
        let session = makeSession(status: .paused, updatedAt: hoursAgo(48))
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [session],
            retentionHours: 24
        )
        #expect(eligible.isEmpty)
    }

    @Test
    func inReviewSessionIsNeverEligible() {
        let session = makeSession(status: .inReview, updatedAt: hoursAgo(48))
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [session],
            retentionHours: 24
        )
        #expect(eligible.isEmpty)
    }

    @Test
    func lockedSessionPastRetentionIsNotEligible() {
        // A locked completed/job session must survive the reaper regardless of
        // age (CROW-569/CROW-573). Unlocking restores normal eligibility.
        let locked = makeSession(
            name: "locked-job",
            status: .completed,
            kind: .job,
            updatedAt: hoursAgo(48),
            locked: true
        )
        let unlocked = makeSession(
            name: "unlocked-job",
            status: .completed,
            kind: .job,
            updatedAt: hoursAgo(48)
        )
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [locked, unlocked],
            retentionHours: 24
        )
        #expect(eligible == [unlocked.id])
    }

    @Test
    func managerSessionIsProtected() {
        let session = makeSession(
            id: AppState.managerSessionID,
            status: .completed,
            updatedAt: hoursAgo(48)
        )
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [session],
            retentionHours: 24
        )
        #expect(eligible.isEmpty)
    }

    @Test
    func nonPrimaryManagerIsExcludedFromCleanup() {
        // A non-primary manager has a fresh UUID (not in protectedSessionIDs),
        // so it must be excluded via its kind rather than its ID.
        let session = makeSession(
            name: "Manager 2",
            status: .completed,
            kind: .manager,
            updatedAt: hoursAgo(48)
        )
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [session],
            retentionHours: 24
        )
        #expect(eligible.isEmpty)
    }

    @Test
    func virtualTabSessionsAreProtected() {
        let protectedIDs = [
            AppState.ticketBoardSessionID,
            AppState.reviewBoardSessionID,
        ]
        let sessions = protectedIDs.map {
            makeSession(id: $0, status: .completed, updatedAt: hoursAgo(48))
        }
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: sessions,
            retentionHours: 24
        )
        #expect(eligible.isEmpty)
    }

    @Test
    func mixedSessionsReturnsOnlyEligible() {
        let expired = makeSession(name: "expired", status: .completed, updatedAt: hoursAgo(25))
        let fresh = makeSession(name: "fresh", status: .completed, updatedAt: hoursAgo(1))
        let active = makeSession(name: "active", status: .active, updatedAt: hoursAgo(48))
        let manager = makeSession(
            id: AppState.managerSessionID,
            name: "manager",
            status: .completed,
            updatedAt: hoursAgo(48)
        )
        let eligible = IssueTracker.sessionsEligibleForCleanup(
            sessions: [expired, fresh, active, manager],
            retentionHours: 24
        )
        #expect(eligible == [expired.id])
    }
}
