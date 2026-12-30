import Foundation
import Testing
import CrowCore
import CrowIPC
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// CROW-1793: `retry-auto-merge` clears the auto-merge watcher's latches on one
/// session's PR and re-evaluates it. The latches are what kept a PR
/// `auto_merge_stuck` until crowd restarted, even after a human fixed what
/// blocked it.
@Suite("retry-auto-merge clears the watcher's latches (CROW-1793)")
@MainActor
struct AutoMergeRetryTests {
    private static func tempStore() -> JSONStore {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-automerge-retry-\(UUID().uuidString)")
        return JSONStore(directory: dir)
    }

    private static let crowMergeLabel = LabelInfo(name: "crow:merge", color: "1D76DB")
    private static let prURL = "https://github.com/corveil/crow/pull/1793"
    /// Not github.com and not a GitLab MR URL: the targeted fetch skips it
    /// without a provider call, so the end-to-end tests stay offline.
    private static let offlinePRURL = "https://git.example.invalid/corveil/crow/pull/1793"
    private static let otherURL = "https://github.com/corveil/crow/pull/1"

    private func makeTracker(
        kind: SessionKind = .work, prURL: String? = prURL, watcherEnabled: Bool = true
    ) -> (tracker: IssueTracker, session: Session, state: AppState) {
        let state = AppState()
        let session = Session(name: "feature/x", kind: kind)
        state.sessions = [session]
        if let prURL {
            state.links[session.id] = [
                SessionLink(sessionID: session.id, label: "PR #1793", url: prURL, linkType: .pr)
            ]
        }
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(), store: Self.tempStore())
        tracker.autoMergeWatcherEnabledProvider = { watcherEnabled }
        return (tracker, session, state)
    }

    /// Labeled and open, repo forbids GitHub auto-merge, checks still running:
    /// evaluates to `.mergeGateHold`, which publishes a verdict
    /// and dispatches nothing.
    private func labeledPendingPR(url: String = prURL) -> PRRecord {
        PRRecord(
            number: 1793, url: url, state: "OPEN",
            mergeable: "MERGEABLE", mergeStateStatus: "BLOCKED", reviewDecision: "REVIEW_REQUIRED",
            isDraft: false, headRefOid: "abc", repoNameWithOwner: "corveil/crow",
            labels: [Self.crowMergeLabel], checksState: "PENDING",
            repoAutoMergeAllowed: false)
    }

    /// The latches a failed direct merge leaves behind.
    private func latchDirectMergeFailed(_ tracker: IssueTracker, url: String) {
        tracker.autoMergeInFlight.insert(url)
        tracker.autoMergePermanentSkips[url] = IssueTracker.AutoMergeSkipReason.directMergeFailed.rawValue
    }

    // MARK: - Clearing

    @Test("a latched PR stays stuck until its latches are cleared, then evaluates afresh")
    func clearingUnsticksTheEvaluation() {
        let (tracker, session, state) = makeTracker()
        latchDirectMergeFailed(tracker, url: Self.prURL)
        let pr = labeledPendingPR()

        let stuck = tracker.evaluateAutoMerge(session: session, byURL: [Self.prURL: pr])
        #expect(stuck.dispatch == .none)
        #expect(state.autoMergeState[session.id]?.phase == .blocked)
        #expect(state.autoMergeState[session.id]?.reason == "direct-merge-failed")

        let cleared = tracker.autoMerge.clearAutoMergeLatches(sessionID: session.id, prURL: Self.prURL)
        #expect(cleared == ["permanent-skip:direct-merge-failed", "in-flight"])
        #expect(state.autoMergeState[session.id] == nil, "the stale verdict goes with the latches")
        #expect(!tracker.autoMergeInFlight.contains(Self.prURL))
        #expect(tracker.autoMergePermanentSkips[Self.prURL] == nil)

        tracker.evaluateAutoMerge(session: session, byURL: [Self.prURL: pr])
        #expect(state.autoMergeState[session.id]?.reason == "merge-gate-hold",
                "the PR is judged on its current state, not the latched one")
        #expect(state.autoMergeState[session.id]?.phase == .stalled)
    }

    @Test("clearing drops the per-head update-branch guard and failure counts for this PR only")
    func clearsUpdateBranchGuardsForThisPROnly() {
        let (tracker, session, _) = makeTracker()
        tracker.autoUpdateBranchAttempted = ["\(Self.prURL)\nabc", "\(Self.prURL)\ndef", "\(Self.otherURL)\nabc"]
        tracker.autoUpdateBranchFailureCounts = ["\(Self.prURL)\nabc": 3, "\(Self.otherURL)\nabc": 1]
        latchDirectMergeFailed(tracker, url: Self.otherURL)

        let cleared = tracker.autoMerge.clearAutoMergeLatches(sessionID: session.id, prURL: Self.prURL)

        #expect(cleared == ["update-branch-attempted", "update-branch-failures"])
        #expect(tracker.autoUpdateBranchAttempted == ["\(Self.otherURL)\nabc"])
        #expect(tracker.autoUpdateBranchFailureCounts == ["\(Self.otherURL)\nabc": 1])
        #expect(tracker.autoMergeInFlight == [Self.otherURL], "another PR's latch is untouched")
        #expect(tracker.autoMergePermanentSkips[Self.otherURL] != nil)
    }

    @Test("clearing leaves autoMergeEnabledAt alone: a merge GitHub accepted is not a latch")
    func keepsAutoMergeEnabledAt() {
        let state = AppState()
        let enabledAt = Date(timeIntervalSince1970: 1_000)
        let session = Session(name: "feature/x", kind: .work, autoMergeEnabledAt: enabledAt)
        state.sessions = [session]
        let tracker = IssueTracker(appState: state, providerManager: ProviderManager(), store: Self.tempStore())

        tracker.autoMerge.clearAutoMergeLatches(sessionID: session.id, prURL: Self.prURL)

        #expect(state.sessions[0].autoMergeEnabledAt == enabledAt)
    }

    // MARK: - retryAutoMerge

    @Test("refused while an attempt is running, and nothing is cleared")
    func refusedMidAttempt() async {
        let (tracker, session, _) = makeTracker()
        tracker.autoMergeInFlight.insert(Self.prURL)
        tracker.autoMergeAttemptsRunning.insert(Self.prURL)

        await #expect(throws: SessionActionError.self) {
            _ = try await tracker.retryAutoMerge(sessionID: session.id)
        }
        #expect(tracker.autoMergeInFlight.contains(Self.prURL), "a running attempt keeps its marker")
    }

    @Test("refused for an unknown session, a review session, and a session or Manager with no PR")
    func preconditions() async {
        let (tracker, _, _) = makeTracker()
        await #expect(throws: SessionActionError.sessionNotFound) {
            _ = try await tracker.retryAutoMerge(sessionID: UUID())
        }

        let (managerTracker, manager, _) = makeTracker(kind: .manager, prURL: nil)
        await #expect(throws: SessionActionError.managerHasNoPR("retry-auto-merge")) {
            _ = try await managerTracker.retryAutoMerge(sessionID: manager.id)
        }

        let (reviewTracker, review, _) = makeTracker(kind: .review)
        await #expect(throws: SessionActionError.reviewSession("retry-auto-merge")) {
            _ = try await reviewTracker.retryAutoMerge(sessionID: review.id)
        }

        let (noPRTracker, noPR, _) = makeTracker(prURL: nil)
        await #expect(throws: SessionActionError.noPRLink("retry-auto-merge")) {
            _ = try await noPRTracker.retryAutoMerge(sessionID: noPR.id)
        }
    }

    @Test("a retry clears, re-evaluates and reports the verdict before and after")
    func retryEndToEnd() async throws {
        let (tracker, session, state) = makeTracker(prURL: Self.offlinePRURL)
        latchDirectMergeFailed(tracker, url: Self.offlinePRURL)
        tracker.evaluateAutoMerge(session: session, byURL: [Self.offlinePRURL: labeledPendingPR(url: Self.offlinePRURL)])
        let before = try #require(state.autoMergeState[session.id])

        let result = try await tracker.retryAutoMerge(sessionID: session.id)

        #expect(result.previous == before)
        #expect(result.cleared == ["permanent-skip:direct-merge-failed", "in-flight"])
        #expect(result.prURL == Self.offlinePRURL)
        // The offline fetch finds nothing, and a never-armed PR earns no verdict.
        #expect(result.dispatch == "none")
        #expect(result.current == nil)
        #expect(result.warning == nil)
        #expect(!tracker.autoMergeInFlight.contains(Self.offlinePRURL))

        let json = result.json
        #expect(json["ok"] == .bool(true))
        #expect(json["session_id"] == .string(session.id.uuidString))
        #expect(json["previous_state"]?.objectValue?["reason"] == .string("direct-merge-failed"))
        #expect(json["auto_merge_state"] == nil)
        #expect(json["warning"] == nil)
    }

    @Test("with the watcher off the retry still clears, and warns that nothing will merge")
    func watcherOffWarns() async throws {
        let (tracker, session, _) = makeTracker(prURL: Self.offlinePRURL, watcherEnabled: false)
        latchDirectMergeFailed(tracker, url: Self.offlinePRURL)

        let result = try await tracker.retryAutoMerge(sessionID: session.id)

        #expect(result.cleared.contains("in-flight"))
        #expect(result.warning?.contains("auto-merge watcher is off") == true)
    }

    /// The same pending PR with `crow:merge` removed, as GitHub would report it
    /// after someone took the label off.
    private func unlabeledPendingPR() -> PRRecord {
        PRRecord(
            number: 1793, url: Self.prURL, state: "OPEN",
            mergeable: "MERGEABLE", mergeStateStatus: "BLOCKED", reviewDecision: "REVIEW_REQUIRED",
            isDraft: false, headRefOid: "abc", repoNameWithOwner: "corveil/crow",
            labels: [], checksState: "PENDING",
            repoAutoMergeAllowed: false)
    }

    /// Serve `pr` from the targeted fetch instead of a provider.
    private func stubFetch(_ tracker: IssueTracker, _ pr: PRRecord) {
        tracker.autoMerge.targetedPRFetch = { _ in
            BoardPoller.StalePRFetchResult(prs: [pr], complete: true)
        }
    }

    @Test("a retry reads the label as fetched: a PR without crow:merge is not treated as labeled")
    func retryNeverAssumesTheLabel() async throws {
        let (tracker, session, state) = makeTracker()
        latchDirectMergeFailed(tracker, url: Self.prURL)
        stubFetch(tracker, unlabeledPendingPR())

        let result = try await tracker.retryAutoMerge(sessionID: session.id)

        #expect(result.dispatch == "none")
        #expect(result.current == nil, "an unlabeled PR earns no auto-merge verdict")
        #expect(state.autoMergeState[session.id] == nil)
        #expect(!tracker.autoMergeInFlight.contains(Self.prURL))
    }

    @Test("the same fetch after add-merge-label is read as labeled: the union is the only difference")
    func addMergeLabelStillAssumesTheLabel() async {
        let (tracker, session, state) = makeTracker()
        stubFetch(tracker, unlabeledPendingPR())

        await tracker.autoMerge.reevaluateAutoMergeAfterLabel(session: session, prURL: Self.prURL)

        #expect(state.autoMergeState[session.id]?.reason == "merge-gate-hold")
    }

    @Test("a labeled PR is re-judged on the fetched state")
    func retryEvaluatesTheFetchedPR() async throws {
        let (tracker, session, _) = makeTracker()
        latchDirectMergeFailed(tracker, url: Self.prURL)
        stubFetch(tracker, labeledPendingPR())

        let result = try await tracker.retryAutoMerge(sessionID: session.id)

        #expect(result.previous == nil)
        #expect(result.cleared == ["permanent-skip:direct-merge-failed", "in-flight"])
        #expect(result.current?.reason == "merge-gate-hold")
        #expect(result.dispatch == "none")
    }

    @Test("a poll during the retry's fetch skips the PR; the retry's evaluation is the next to judge it")
    func pollDuringTheFetchDoesNotJudgeThePR() async throws {
        let (tracker, session, state) = makeTracker()
        latchDirectMergeFailed(tracker, url: Self.prURL)
        let gate = AsyncGate()
        let started = AsyncGate()
        tracker.autoMerge.targetedPRFetch = { [labeled = labeledPendingPR()] _ in
            await started.open()
            await gate.wait()
            return BoardPoller.StalePRFetchResult(prs: [labeled], complete: true)
        }

        let retry = Task { try await tracker.retryAutoMerge(sessionID: session.id) }
        await started.wait()

        // A board poll lands mid-fetch, with its own snapshot of the PR.
        let poll = tracker.evaluateAutoMerge(session: session, byURL: [Self.prURL: labeledPendingPR()])
        #expect(poll.dispatch == .none)
        #expect(poll.skip?.hasSuffix(":direct-merge-failed") == true,
                "the latches still hold the PR while the retry fetches")
        // A second retry of the same PR waits its turn.
        await #expect(throws: SessionActionError.self) {
            _ = try await tracker.retryAutoMerge(sessionID: session.id)
        }

        await gate.open()
        let result = try await retry.value
        #expect(result.cleared == ["permanent-skip:direct-merge-failed", "in-flight"])
        #expect(state.autoMergeState[session.id]?.reason == "merge-gate-hold")
        #expect(tracker.autoMerge.retriesRunning.isEmpty)
    }

    @Test("a PR nothing latched holds no in-flight marker once the retry ends, and reports none cleared")
    func unlatchedRetryLeavesNoMarker() async throws {
        let (tracker, session, _) = makeTracker()
        stubFetch(tracker, labeledPendingPR())

        let result = try await tracker.retryAutoMerge(sessionID: session.id)

        #expect(result.cleared.isEmpty)
        #expect(!tracker.autoMergeInFlight.contains(Self.prURL))
    }

    @Test("a block the re-evaluation hits again is a warning")
    func blockedAgainWarns() {
        let (tracker, session, state) = makeTracker()
        state.sessions[0].mergeSetting = .chosen(.ship)
        let blocked = IssueTracker.AutoMergeSkipReason.directMergeFailed.state(repo: "corveil/crow")
        #expect(tracker.autoMerge.retryWarning(sessionID: session.id, current: blocked)?.hasPrefix("Retried, and auto-merge is blocked again") == true)
        let stalled = IssueTracker.AutoMergeSkipReason.mergeGateHold.state(repo: "corveil/crow")
        #expect(tracker.autoMerge.retryWarning(sessionID: session.id, current: stalled) == nil)
        // Crow merges only Ship, so a retry changes nothing until it is.
        state.sessions[0].mergeSetting = .chosen(.hold)
        #expect(tracker.autoMerge.retryWarning(sessionID: session.id, current: nil)?.contains("set to Hold") == true)
    }

    @Test("an attempt run through runAttempt is marked running until it ends")
    func runAttemptTracksTheTask() async {
        let (tracker, _, _) = makeTracker()
        let gate = AsyncGate()
        tracker.autoMerge.runAttempt(prURL: Self.prURL) { _ in await gate.wait() }
        #expect(tracker.autoMerge.retryRefusal(prURL: Self.prURL) != nil)
        await gate.open()
        for _ in 0..<100 where tracker.autoMergeAttemptsRunning.contains(Self.prURL) {
            await Task.yield()
        }
        #expect(tracker.autoMerge.retryRefusal(prURL: Self.prURL) == nil)
    }
}

/// A one-shot latch an attempt can wait on.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

/// crowd's half of MCP `retry_auto_merge` (CROW-1793): `retry-auto-merge` with
/// an `mcp_origin` runs the `sessions:status` guards before the RPC's body.
/// The body is stubbed; the daemon passes the tracker call as `apply`.
@Suite("MCP retry_auto_merge in crowd (CROW-1793)")
@MainActor
struct MCPRetryAutoMergeTests {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _ids: [UUID] = []
        var ids: [UUID] { lock.withLock { _ids } }
        func record(_ id: UUID) { lock.withLock { _ids.append(id) } }
    }

    static let caller = MCPCaller(
        kind: .oauth, credentialID: UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000001")!,
        tokenID: UUID(), label: "Claude", tokenPrefix: "AbCd1234")
    static let origin = MCPWriteOrigin(caller: caller, tool: "retry_auto_merge")

    private func call(
        _ sessions: [Session], session: UUID, calls: Calls, failure: (any Error)? = nil
    ) async throws -> [String: JSONValue] {
        let appState = AppState()
        appState.sessions = sessions
        return try await EngineMCPGuard.retryAutoMerge(
            origin: Self.origin,
            params: ["session_id": .string(session.uuidString), MCPWriteOrigin.paramKey: Self.origin.json],
            appState: appState, limiter: MCPRateLimiter(),
            apply: { id in
                if let failure { throw failure }
                calls.record(id)
                return ["ok": .bool(true), "dispatch": .string("enable")]
            })
    }

    @Test("a work session reaches the RPC body")
    func applies() async throws {
        let session = Session(name: "work", kind: .work)
        let calls = Calls()
        let result = try await call([session], session: session.id, calls: calls)
        #expect(calls.ids == [session.id])
        #expect(result["dispatch"] == .string("enable"))
    }

    @Test("refused before the body: blocked from MCP writes, the primary Manager, any Manager, an unknown session")
    func refusals() async {
        var blocked = Session(name: "blocked", kind: .work)
        blocked.mcpWritesBlocked = true
        let manager = Session(name: "Manager 2", kind: .manager)
        let primary = Session(id: AppState.managerSessionID, name: "Manager", kind: .manager)
        let cases: [(UUID, String)] = [
            (blocked.id, "blocked MCP writes"),
            (manager.id, "Manager session"),
            (AppState.managerSessionID, "primary Manager"),
            (UUID(), "Session not found"),
        ]
        for (id, needle) in cases {
            let calls = Calls()
            do {
                _ = try await call([blocked, manager, primary], session: id, calls: calls)
                Issue.record("expected a refusal containing \"\(needle)\"")
            } catch {
                #expect(error.localizedDescription.contains(needle), "\(error.localizedDescription)")
            }
            #expect(calls.ids.isEmpty)
        }
    }

    @Test("the body's own refusal reaches the caller")
    func bodyErrorPropagates() async {
        let session = Session(name: "work", kind: .work)
        await #expect(throws: SessionActionError.reviewSession("retry-auto-merge")) {
            _ = try await call([session], session: session.id, calls: Calls(),
                               failure: SessionActionError.reviewSession("retry-auto-merge"))
        }
    }
}
