import CrowCore
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// crow#1919: a "changes requested" review gets one prompt and one retry, then
/// the session waits on the operator. The tracker and the coordinator are
/// wired as crowd wires them.
@MainActor
@Suite("Changes-requested prompt limit (crow#1919)")
struct ChangesRequestedPromptLimitTests {
    private static let prURL = "https://github.com/foo/bar/pull/9"
    private static let reviewAt = Date(timeIntervalSince1970: 1_700_000_000)

    @MainActor
    private final class Crowd {
        final class Pane {
            var delivered: [String] = []
            var command = "claude"
            var refuses = false
            /// The SDK runtime's answers: refuse this many sends, then accept.
            var runtimeRefusals = 0
            var runtimeHold: AgentInputHold?
        }
        struct Refused: Error {}

        let appState = AppState()
        let store: JSONStore
        let tracker: IssueTracker
        let coordinator: AutoRespondCoordinator
        let pane = Pane()
        let session: Session
        var stops: [ReviewPromptStop] = []

        /// A crowd on `dir`. A second one on the same `dir` is a restart: it
        /// has only what `store.json` kept.
        /// `sdk` sends prompts to a fake SDK runtime instead of the pane.
        init(dir: URL, sdk: Bool = false) {
            store = JSONStore(directory: dir)
            if store.data.sessions.isEmpty {
                let session = sdk
                    ? Session(name: "work", kind: .work, agentRuntime: .sdk) : Session(name: "work", kind: .work)
                store.mutate {
                    $0.sessions = [session]
                    $0.links = [SessionLink(
                        sessionID: session.id, label: "PR #9",
                        url: ChangesRequestedPromptLimitTests.prURL, linkType: .pr)]
                }
            }
            session = store.data.sessions[0]
            appState.sessions = [session]
            appState.links[session.id] = store.data.links
            let terminal = SessionTerminal(sessionID: session.id, name: "Claude", cwd: "/work", isManaged: true)
            appState.terminals[session.id] = [terminal]
            appState.terminalReadiness[terminal.id] = .agentLaunched
            appState.hookState(for: session.id).activityState = .done
            if sdk {
                appState.hookState(for: session.id).runtimeStatus = RuntimeSessionStatus(
                    runner: .live, activity: .done, agentState: .idle)
            }

            tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: store)
            var route: (@MainActor (UUID) -> AgentInputRoute)?
            if sdk { route = { _ in .runtime } }
            coordinator = AutoRespondCoordinator(
                appState: appState, providerManager: ProviderManager(),
                settingsProvider: { AutoRespondSettings(respondToChangesRequested: true, respondToFailedChecks: true) },
                delivery: .init(
                    canSend: { _ in true },
                    deliver: { [pane] _, text in
                        if pane.refuses { throw Refused() }
                        pane.delivered.append(text)
                    },
                    paneCommand: { [pane] _ in pane.command },
                    route: route,
                    runtimeHold: { [pane] _ in pane.runtimeHold },
                    sendToRuntime: { [pane] _, text, _, _ in
                        if pane.runtimeRefusals > 0 {
                            pane.runtimeRefusals -= 1
                            throw Refused()
                        }
                        pane.delivered.append(text)
                    }))
            tracker.respondToChangesRequestedProvider = { true }
            tracker.onPRStatusTransitions = { [coordinator] in coordinator.handle($0) }
            coordinator.onChangesRequestedPrompted = { [weak tracker] in tracker?.noteChangesRequestedPrompt($0) }
            coordinator.onChangesRequestedPromptLost = { [weak tracker] in tracker?.noteChangesRequestedPromptLost($0) }
            tracker.changesRequestedPromptQueuedProvider = { [coordinator] in
                coordinator.isChangesRequestedPromptQueued(sessionID: $0, prURL: $1)
            }
            tracker.onReviewPromptsStopped = { [weak self] _, _, stop in self?.stops.append(stop) }
        }

        /// `count` polls, each with the prompt cooldown already over unless
        /// `cooldownOver` is false.
        func poll(
            _ count: Int = 1, reviewAt: Date = ChangesRequestedPromptLimitTests.reviewAt,
            commitAt: Date? = nil, checks: String = "SUCCESS", sha: String = "aaa",
            cooldownOver: Bool = true
        ) {
            let pr = PRRecord(
                number: 9, url: ChangesRequestedPromptLimitTests.prURL, state: "OPEN", mergeable: "MERGEABLE",
                mergeStateStatus: "CLEAN", reviewDecision: "CHANGES_REQUESTED", isDraft: false,
                headRefName: "feature/x", headRefOid: sha, baseRefName: "main",
                repoNameWithOwner: "foo/bar", labels: [], linkedIssueReferences: [], checksState: checks,
                failedCheckNames: checks == "FAILURE" ? ["build"] : [],
                latestReviewStates: ["CHANGES_REQUESTED"], lastChangesRequestedAt: reviewAt,
                lastSubstantiveCommitAt: commitAt)
            for _ in 0..<count {
                if cooldownOver { endCooldown() }
                tracker.applyPRStatuses(viewerPRs: [pr])
            }
        }

        /// Let the runtime sends finish, releasing requeued ones as crowd's
        /// 2 s loop does, until nothing is held or in flight.
        func drain() async {
            for _ in 0..<500 {
                if coordinator.sessionsWithHeldPrompts.isEmpty { return }
                coordinator.releaseRuntimeHolds()
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            Issue.record("the runtime sends never settled")
        }

        private func endCooldown() {
            let past = Date().addingTimeInterval(-IssueTracker.needsRefineCooldown - 1)
            if tracker.lastRefineDispatchAt[ChangesRequestedPromptLimitTests.prURL] != nil {
                tracker.lastRefineDispatchAt[ChangesRequestedPromptLimitTests.prURL] = past
            }
        }

        var record: ChangesRequestedPrompts? { store.data.links.first?.changesRequestedPrompts }
        var stop: ReviewPromptStop? { appState.reviewPromptStops[session.id] }
        var activity: AgentActivityState {
            get { appState.hookState(for: session.id).activityState }
            set { appState.hookState(for: session.id).activityState = newValue }
        }
    }

    private func tempDir() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1919-\(UUID().uuidString)")
    }

    @Test func anUnchangedReviewIsPromptedTwiceThenWaitsOnTheOperator() {
        let crowd = Crowd(dir: tempDir())
        crowd.poll(2) // the first poll of a PR never prompts
        #expect(crowd.pane.delivered.count == 1)
        crowd.poll() // the stalled agent's one retry
        #expect(crowd.pane.delivered.count == 2)
        #expect(crowd.stop == nil)

        crowd.poll(50)
        #expect(crowd.pane.delivered.count == 2)
        #expect(crowd.stop != nil)
        #expect(crowd.stops.count == 1)
    }

    @Test func theRetryKeepsItsCooldownBeforeTheStop() {
        let crowd = Crowd(dir: tempDir())
        crowd.poll(3)
        #expect(crowd.pane.delivered.count == 2)
        crowd.poll(5, cooldownOver: false)
        #expect(crowd.stop == nil && crowd.stops.isEmpty)
        crowd.poll()
        #expect(crowd.stop != nil)
    }

    @Test func aNewReviewStartsTheCountAgain() {
        let crowd = Crowd(dir: tempDir())
        crowd.poll(10)
        #expect(crowd.pane.delivered.count == 2)

        let later = Self.reviewAt.addingTimeInterval(3600)
        crowd.poll(reviewAt: later)
        #expect(crowd.pane.delivered.count == 3)
        #expect(crowd.stop == nil)
        crowd.poll(10, reviewAt: later)
        #expect(crowd.pane.delivered.count == 4)
        #expect(crowd.stops.count == 2)

        // The later review is dismissed: the earlier one is no new request.
        crowd.poll(10)
        #expect(crowd.pane.delivered.count == 4)
        #expect(crowd.stops.count == 2)
    }

    @Test func aRestartKeepsTheCountAndTheNotification() {
        let dir = tempDir()
        let first = Crowd(dir: dir)
        first.poll(2)
        #expect(first.record?.prompts == 1)

        // Restarted within the cooldown, which now runs from the stored prompt.
        let second = Crowd(dir: dir)
        second.poll(3)
        #expect(second.pane.delivered.isEmpty)
        // Past it: the one retry, and no third prompt.
        backdate(second)
        second.poll(10)
        #expect(second.pane.delivered.count == 1)
        #expect(second.stops.count == 1)

        let third = Crowd(dir: dir)
        backdate(third)
        third.poll(10)
        #expect(third.pane.delivered.isEmpty)
        #expect(third.stops.isEmpty)
        #expect(third.stop != nil)
    }

    private func backdate(_ crowd: Crowd) {
        crowd.appState.links[crowd.session.id]?[0].changesRequestedPrompts?.lastPromptAt =
            Date().addingTimeInterval(-IssueTracker.needsRefineCooldown - 60)
    }

    @Test func aPromptThatReachedNoAgentIsNotCounted() {
        let crowd = Crowd(dir: tempDir())
        crowd.pane.refuses = true
        crowd.poll(6)
        #expect(crowd.record == nil)
        #expect(crowd.stops.isEmpty)
        crowd.pane.refuses = false
        crowd.poll(10)
        #expect(crowd.pane.delivered.count == 2)
    }

    // MARK: - SDK sessions

    @Test func anSDKPromptTheRuntimeAcceptsIsCounted() async {
        let crowd = Crowd(dir: tempDir(), sdk: true)
        for _ in 0..<10 {
            crowd.poll()
            await crowd.drain()
        }
        #expect(crowd.pane.delivered.count == 2)
        #expect(crowd.record?.prompts == 2)
        #expect(crowd.stops.count == 1)
    }

    /// `held`: the first prompt waits for the runner before it is refused.
    @Test(arguments: [false, true])
    func anSDKPromptTheRuntimeKeepsRefusingIsNotCounted(held: Bool) async {
        let crowd = Crowd(dir: tempDir(), sdk: true)
        crowd.poll()
        crowd.pane.runtimeRefusals = 2 * AutoRespondCoordinator.maxRuntimeAttempts
        if held { crowd.pane.runtimeHold = .runnerDetached }
        for _ in 0..<2 {
            crowd.poll()
            #expect(crowd.record?.prompts == 1)
            crowd.pane.runtimeHold = nil
            await crowd.drain()
            #expect(crowd.record?.prompts == 0, "given up on, so taken off the count")
        }
        #expect(crowd.pane.runtimeRefusals == 0)
        #expect(crowd.pane.delivered.isEmpty)
        #expect(crowd.stops.isEmpty)

        // The runtime takes messages again: the review still gets both prompts.
        for _ in 0..<10 {
            crowd.poll()
            await crowd.drain()
        }
        #expect(crowd.pane.delivered.count == 2)
        #expect(crowd.stops.count == 1)
    }

    @Test func aLostPromptOfAnEarlierReviewLeavesALaterOnesCountAlone() {
        let later = Self.reviewAt.addingTimeInterval(3600)
        let record = ChangesRequestedPrompts(reviewedAt: later, prompts: 1, lastPromptAt: later)
        #expect(record.removingPrompt(forReviewAt: Self.reviewAt) == nil)
        #expect(record.removingPrompt(forReviewAt: later)?.prompts == 0)
        #expect(record.removingPrompt(forReviewAt: later)?.removingPrompt(forReviewAt: later) == nil)
    }

    @Test func aHeldPromptIsNeitherRepeatedNorGivenUpOn() {
        let crowd = Crowd(dir: tempDir())
        // The agent's pane is at a shell: the prompt waits for a relaunch.
        crowd.pane.command = "zsh"
        crowd.poll(10)
        #expect(crowd.record?.prompts == 1)
        #expect(crowd.coordinator.isChangesRequestedPromptQueued(sessionID: crowd.session.id, prURL: Self.prURL))
        #expect(crowd.stops.isEmpty)
    }

    @Test func aWorkingAgentIsNotShownAsStopped() {
        let crowd = Crowd(dir: tempDir())
        crowd.poll(10)
        #expect(ReviewPromptStopJSON.field(for: crowd.session, appState: crowd.appState) != .null)
        // Right away, before the next poll.
        crowd.activity = .working
        #expect(ReviewPromptStopJSON.field(for: crowd.session, appState: crowd.appState) == .null)
        crowd.poll()
        #expect(crowd.stop == nil)
        // Back at rest with nothing pushed: shown again, not announced again.
        crowd.activity = .done
        crowd.poll()
        #expect(crowd.stop != nil)
        #expect(crowd.stops.count == 1)
    }

    @Test func aFixTakesTheStopDown() {
        let crowd = Crowd(dir: tempDir())
        crowd.poll(10)
        crowd.poll(commitAt: Self.reviewAt.addingTimeInterval(60), sha: "bbb")
        #expect(crowd.stop == nil)
        #expect(crowd.pane.delivered.count == 2)
    }

    @Test func failingChecksStillPromptAfterTheStop() {
        let crowd = Crowd(dir: tempDir())
        crowd.poll(10)
        crowd.poll(checks: "FAILURE", sha: "bbb")
        #expect(crowd.pane.delivered.count == 3)
        #expect(crowd.record?.prompts == 2)
    }

    @Test func theOperatorsOwnAddressChangesIsNotCounted() {
        let crowd = Crowd(dir: tempDir())
        crowd.poll()
        #expect(crowd.coordinator.dispatchManual(action: .addressChanges, sessionID: crowd.session.id).isSent)
        #expect(crowd.record == nil)
    }
}
