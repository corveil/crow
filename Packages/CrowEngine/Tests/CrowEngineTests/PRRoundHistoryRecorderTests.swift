import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1911: polls go in at `IssueTracker.applyPRStatuses`, through
/// auto-respond, and the counts are read back from `store.json`.
@Suite("Fix rounds and turns per PR (crow#1911)")
@MainActor
struct PRRoundHistoryRecorderTests {
    private let prURL = "https://github.com/acme/app/pull/9"
    private let firstReview = Date(timeIntervalSince1970: 1_800_000_000)

    /// One crowd run. Another over the same directory is a restart: nothing in
    /// memory, the store read back from disk.
    @MainActor
    private final class Crowd {
        final class Pane {
            var delivered = 0
            var command = "claude"
            var refuses = false
        }
        struct Refused: Error {}

        let appState = AppState()
        let service: SessionService
        let tracker: IssueTracker
        let coordinator: AutoRespondCoordinator
        let pane = Pane()

        init(dir: URL, sessions: [Session], prURL: String, respond: Bool = true) {
            service = SessionService(store: JSONStore(directory: dir), appState: appState)
            tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: service.store)
            coordinator = AutoRespondCoordinator(
                appState: appState, providerManager: ProviderManager(),
                settingsProvider: { AutoRespondSettings(respondToChangesRequested: respond, respondToFailedChecks: true) },
                delivery: .init(
                    canSend: { _ in true },
                    deliver: { [pane] _, _ in
                        if pane.refuses { throw Refused() }
                        pane.delivered += 1
                    },
                    paneCommand: { [pane] _ in pane.command }))
            for session in sessions {
                appState.sessions.append(session)
                appState.links[session.id] = [
                    SessionLink(sessionID: session.id, label: "PR #9", url: prURL, linkType: .pr)]
                let terminal = SessionTerminal(sessionID: session.id, name: "Claude", cwd: "/work", isManaged: true)
                appState.terminals[session.id] = [terminal]
                appState.terminalReadiness[terminal.id] = .agentLaunched
                appState.hookState(for: session.id).activityState = .idle
            }
            tracker.respondToChangesRequestedProvider = { respond }
            tracker.onPRStatusTransitions = { [coordinator] in coordinator.handle($0) }
            coordinator.onFixPrompted = { [prRounds = service.prRounds] in prRounds.recordFix(prURL: $0, verdict: $1) }
        }

        /// One poll, with the per-PR prompt cooldown already over.
        func poll(_ pr: PRRecord) {
            tracker.prStatus.lastRefineDispatchAt = [:]
            tracker.applyPRStatuses(viewerPRs: [pr])
        }
        var fixRounds: Int? { service.store.data.prRoundHistory?.values.first?.fixRounds }
    }

    private func tempDir() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1911-\(UUID().uuidString)")
    }

    private func work(_ name: String = "work") -> Session { Session(name: name, kind: .work) }

    private func record(
        decision: String = "", reviewedAt: Date? = nil, selfReview: SelfReviewState = .missing, sha: String = "aaa"
    ) -> PRRecord {
        PRRecord(
            number: 9, url: prURL, state: "OPEN", mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
            reviewDecision: decision, isDraft: false, headRefName: "feature/x", headRefOid: sha,
            baseRefName: "main", repoNameWithOwner: "acme/app", labels: [], linkedIssueReferences: [],
            checksState: "SUCCESS", failedCheckNames: [],
            latestReviewStates: decision.isEmpty ? [] : [decision],
            lastChangesRequestedAt: reviewedAt,
            lastSubstantiveCommitAt: reviewedAt?.addingTimeInterval(-600), selfReviewState: selfReview)
    }
    private func changeRequest(_ at: Date) -> PRRecord { record(decision: "CHANGES_REQUESTED", reviewedAt: at) }

    // MARK: - Fix rounds

    @Test func aChangeRequestCountsOnceThroughCooldownReFiresAndARestart() {
        let dir = tempDir()
        let session = work()
        let first = Crowd(dir: dir, sessions: [session], prURL: prURL)
        first.poll(changeRequest(firstReview))
        #expect(first.fixRounds == nil, "a PR's first poll never prompts")
        first.poll(changeRequest(firstReview))
        #expect(first.fixRounds == 1)
        first.poll(changeRequest(firstReview))
        #expect(first.pane.delivered == 2, "the cooldown re-fire prompts again")
        #expect(first.fixRounds == 1)

        let second = Crowd(dir: dir, sessions: [session], prURL: prURL)
        second.poll(changeRequest(firstReview))
        second.poll(changeRequest(firstReview))
        #expect(second.pane.delivered == 1)
        #expect(second.fixRounds == 1)

        second.poll(changeRequest(firstReview.addingTimeInterval(3600)))
        #expect(second.fixRounds == 2)
    }

    @Test func twoSessionsOnOnePRCountAVerdictOnce() {
        let crowd = Crowd(dir: tempDir(), sessions: [work("a"), work("b")], prURL: prURL)
        crowd.poll(record(selfReview: .failing))
        #expect(crowd.pane.delivered == 2, "a failed self-review prompts both")
        #expect(crowd.fixRounds == 1)
        // Which session a change request goes to doesn't matter either.
        for session in crowd.appState.sessions {
            crowd.coordinator.handle([PRStatusTransition(
                kind: .changesRequested, sessionID: session.id, prURL: prURL, changesRequestedAt: firstReview)])
        }
        #expect(crowd.pane.delivered == 4)
        #expect(crowd.fixRounds == 2)
    }

    @Test func aFailedSelfReviewCountsOncePerHead() {
        let dir = tempDir()
        let session = work()
        let first = Crowd(dir: dir, sessions: [session], prURL: prURL)
        first.poll(record(selfReview: .failing, sha: "aaa"))
        first.poll(record(selfReview: .failing, sha: "aaa"))
        #expect(first.fixRounds == 1)
        first.poll(record(selfReview: .pending, sha: "bbb"))
        first.poll(record(selfReview: .failing, sha: "bbb"))
        #expect(first.fixRounds == 2)
        // A restart sees the failing head as new and prompts again.
        let second = Crowd(dir: dir, sessions: [session], prURL: prURL)
        second.poll(record(selfReview: .failing, sha: "bbb"))
        #expect(second.pane.delivered == 1)
        #expect(second.fixRounds == 2)
    }

    @Test func aHeldPromptCountsAndAnUndeliveredOneDoesNot() {
        let held = Crowd(dir: tempDir(), sessions: [work()], prURL: prURL)
        held.pane.command = "zsh"
        held.poll(record(selfReview: .failing))
        #expect(held.pane.delivered == 0)
        #expect(held.fixRounds == 1)

        let refused = Crowd(dir: tempDir(), sessions: [work()], prURL: prURL)
        refused.pane.refuses = true
        refused.poll(record(selfReview: .failing))
        #expect(refused.fixRounds == nil)
    }

    @Test func reviewSessionsAndFailingChecksCountNothing() {
        let crowd = Crowd(dir: tempDir(), sessions: [Session(name: "review", kind: .review), work()], prURL: prURL)
        crowd.coordinator.handle([
            PRStatusTransition(
                kind: .selfReviewFailed, sessionID: crowd.appState.sessions[0].id, prURL: prURL, headSha: "aaa"),
            PRStatusTransition(
                kind: .checksFailing, sessionID: crowd.appState.sessions[1].id, prURL: prURL, headSha: "aaa"),
        ])
        #expect(crowd.pane.delivered == 1)
        #expect(crowd.fixRounds == nil)
    }

    /// With auto-respond off nothing is prompted, so the operator's click is
    /// what counts the verdict, once.
    @Test func addressChangesCountsAVerdictNotCountedYet() {
        let session = work()
        let crowd = Crowd(dir: tempDir(), sessions: [session], prURL: prURL, respond: false)
        crowd.poll(changeRequest(firstReview))
        crowd.poll(changeRequest(firstReview))
        #expect(crowd.fixRounds == nil)
        #expect(crowd.coordinator.dispatchManual(action: .fixChecks, sessionID: session.id).isSent)
        #expect(crowd.fixRounds == nil)
        #expect(crowd.coordinator.dispatchManual(action: .addressChanges, sessionID: session.id).isSent)
        #expect(crowd.coordinator.dispatchManual(action: .addressChanges, sessionID: session.id).isSent)
        #expect(crowd.fixRounds == 1)
    }

    // MARK: - Turns

    private func runTurn(_ n: Int, _ session: UUID, in events: AgentEventStore) async throws {
        try await events.append(session: session, events: [
            AgentEventInput(eventID: "\(session)-s\(n)", event: SessionAttentionRecorderTests.event(
                session, .turnStarted(AgentRuntimeTurnStarted(turnID: "t\(n)", status: .running)))),
            AgentEventInput(eventID: "\(session)-c\(n)", event: SessionAttentionRecorderTests.event(
                session, .turnCompleted(AgentRuntimeTurnCompleted(turnID: "t\(n)", status: .completed, usage: AgentRuntimeTurnUsage(totalInputTokens: 1, outputTokens: 1), durationMs: 10)))),
        ])
    }

    @Test func turnsAddUpPerSideAndSurviveDeletingTheSessions() async throws {
        let review = Session(name: "review", kind: .review)
        let a = work("a"), b = work("b"), terminal = work("terminal")
        let crowd = Crowd(dir: tempDir(), sessions: [review, a, b, terminal], prURL: prURL)
        let events = try AgentEventStore.inMemory()
        crowd.service.prRounds.events = events
        for n in 1...3 { try await runTurn(n, a.id, in: events) }
        try await runTurn(1, b.id, in: events)
        for n in 1...2 { try await runTurn(n, review.id, in: events) }

        await crowd.service.prRounds.recordTurns()
        await crowd.service.prRounds.recordTurns()
        await crowd.service.prRounds.recordTurns(sessionID: a.id)
        func summary() -> PRRoundSummary? {
            PRRoundSummary(history: crowd.service.store.data.prRoundHistory?[prURL], ledger: nil)
        }
        #expect(summary()?.workTurns == 4)
        #expect(summary()?.reviewTurns == 2)

        // A turn nothing recorded yet is caught by the delete.
        try await runTurn(4, a.id, in: events)
        for session in [review, a, b, terminal] {
            crowd.appState.terminals[session.id] = []
            await crowd.service.deleteSession(id: session.id)
            try await events.deleteSession(session.id)
        }
        #expect(crowd.appState.sessions.isEmpty)
        await crowd.service.prRounds.recordTurns()
        #expect(summary()?.workTurns == 5)
        #expect(summary()?.reviewTurns == 2)
    }

    @Test func aSessionWithNoTurnDataIsUnknown() async throws {
        let crowd = Crowd(dir: tempDir(), sessions: [work()], prURL: prURL)
        crowd.service.prRounds.events = try AgentEventStore.inMemory()
        await crowd.service.prRounds.recordTurns()
        #expect(crowd.service.store.data.prRoundHistory == nil)
    }

    @Test func committedTurnsAreFollowed() async throws {
        let session = work()
        let crowd = Crowd(dir: tempDir(), sessions: [session], prURL: prURL)
        let events = try AgentEventStore.inMemory()
        let recorder = crowd.service.prRounds
        recorder.events = events
        try await runTurn(1, session.id, in: events)
        let follower = Task.detached { await PRRoundHistoryRecorder.follow(events, recorder: recorder) }
        func turns() -> Int? { crowd.service.store.data.prRoundHistory?[prURL]?.workTurns?[session.id.uuidString] }
        for _ in 1...250 where turns() == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(turns() == 1, "what ran before crowd started")
        try await runTurn(2, session.id, in: events)
        for _ in 1...250 where turns() == 1 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(turns() == 2)
        await events.close()
        await follower.value
    }

    // MARK: - Review rounds

    /// The kickoff's ledger drops a PR after 90 days; its history doesn't.
    @Test func theHistoryOutlivesTheLedgersPrune() {
        let service = SessionService(store: JSONStore(directory: tempDir()), appState: AppState())
        let old = "https://github.com/acme/app/pull/1"
        let now = Date()
        service.store.mutate {
            $0.reviewRounds = [old: ReviewRoundLedger(started: 3, updatedAt: now.addingTimeInterval(-91 * 86_400))]
        }
        service.review.recordReviewRoundStarted(prURL: prURL, round: 1, now: now)
        #expect(service.store.data.reviewRounds?[old] == nil)
        #expect(service.store.data.prRoundHistory?[old] == PRRoundHistory(reviewRounds: 3))
        #expect(service.store.data.prRoundHistory?[prURL] == PRRoundHistory(reviewRounds: 1))

        // The ledger starts over on it, as before; the history adds up.
        service.review.recordReviewRoundStarted(prURL: old, round: 1, now: now)
        #expect(service.review.reviewRoundLedger(forPRURL: old)?.started == 1)
        #expect(service.store.data.prRoundHistory?[old]?.reviewRounds == 4)
        withExtendedLifetime(service) {}
    }
}
