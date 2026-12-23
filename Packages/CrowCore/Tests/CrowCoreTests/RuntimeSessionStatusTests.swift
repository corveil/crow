import Foundation
import Testing
@testable import CrowCore

/// The SDK session status derivation (#1621): the table's rows and their
/// order, the hold before leaving `working`, unseen completion, and the
/// `doing_now` line for every kind of work, from the projections (#1619).
@Suite struct RuntimeSessionStatusTests {
    static let session = UUID(uuidString: "1621A11B-5E55-4D0E-9A7C-3B1D2E4F5A61")!
    static let now = RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:10.000Z")!

    static func row(
        run: AgentRunStatus? = nil, active: Bool = false, doingNow: String? = nil,
        subagents: Int = 0, background: [AgentTaskKind] = [], error: AgentFailureClass? = nil,
        resetAt: String? = nil, completedAt: String? = nil, startedAt: String? = "2026-12-08T20:00:00.000Z"
    ) -> AgentSessionStatus {
        AgentSessionStatus(
            sessionID: session, runStatus: run, activeTurnID: active ? "turn:t1" : nil,
            activityStartedAt: startedAt, doingNow: doingNow, runningSubagents: subagents,
            backgroundTasks: background.enumerated().map { index, kind in
                AgentBackgroundTaskSummary(
                    taskID: "task\(index)", kind: kind, description: "Task \(index)",
                    startedAt: "2026-12-08T20:00:0\(index + 1).000Z")
            },
            lastErrorClass: error, lastError: error.map { "failed: \($0.rawValue)" },
            lastErrorResetAt: resetAt, latestTurnCompletedAt: completedAt)
    }

    static func request(
        _ id: String, _ kind: AgentRequestKind, at createdAt: String = "2026-12-08T20:00:05.000Z",
        tool: String? = "Bash", questions: [AgentRuntimeQuestion]? = nil
    ) -> AgentRuntimeRequest {
        AgentRuntimeRequest(
            requestID: id, turnID: "turn:t1", kind: kind, status: .pending,
            responseCapability: .live(supportsFeedback: true), createdAt: createdAt, toolName: tool,
            questions: questions)
    }

    static func derive(
        _ runner: RuntimeRunnerPhase, _ status: AgentSessionStatus?,
        pending: [AgentRuntimeRequest] = [], now: Date = now
    ) -> RuntimeSessionStatus {
        RuntimeSessionStatus.derive(
            .init(runner: runner, status: status, pendingRequests: pending), now: now)
    }

    /// With a live runner.
    static func derive(
        _ status: AgentSessionStatus?, pending: [AgentRuntimeRequest] = [], now: Date = now
    ) -> RuntimeSessionStatus {
        derive(.live, status, pending: pending, now: now)
    }

    static func expectRow(
        _ s: RuntimeSessionStatus, _ activity: AgentActivityState, _ attention: RuntimeAttention?,
        _ agentState: AgentReadinessState, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(s.activity == activity, sourceLocation: sourceLocation)
        #expect(s.attention == attention, sourceLocation: sourceLocation)
        #expect(s.agentState == agentState, sourceLocation: sourceLocation)
    }

    // MARK: - Every row

    @Test func runnerGoneReadsExited() {
        let s = Self.derive(.gone, Self.row(run: .running, active: true, doingNow: "Running swift"))
        Self.expectRow(s, .idle, nil, .exited)
        #expect(s.doingNow == nil)
        #expect(s.workingSince == nil)
        #expect(!s.runnerIsLive)
    }

    @Test func runnerStartingReadsStarting() {
        let s = Self.derive(.starting, nil)
        Self.expectRow(s, .idle, nil, .starting)
        #expect(s.doingNow == nil)
    }

    @Test func parkedRunnerReadsIdleAndTakesInput() {
        // crow#1818: crowd parks only a runner whose last run ended.
        let s = Self.derive(.parked, Self.row(run: .completed, completedAt: "2026-12-08T20:00:05.000Z"))
        Self.expectRow(s, .done, nil, .idle)
        #expect(!s.runnerIsLive)
        #expect(s.agentTakesInput)
        #expect(Self.derive(.parked, nil).agentState == .idle, "no run yet")
        #expect(Self.derive(.live, nil).agentTakesInput)
        #expect(!Self.derive(.gone, nil).agentTakesInput)
        #expect(!Self.derive(.starting, nil).agentTakesInput)
    }

    @Test(arguments: [
        AgentRequestKind.command, .fileRead, .fileChange, .mcpElicitation, .permission,
    ])
    func aPendingApprovalOfAnyKindIsAPermissionPrompt(_ kind: AgentRequestKind) {
        let request = Self.request("r1", kind)
        let s = Self.derive(Self.row(run: .waiting, active: true), pending: [request])
        Self.expectRow(s, .waiting, .permissionPrompt, .waitingPermission)
        #expect(s.pendingRequest == request)
        #expect(s.attentionSince == RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:05.000Z"))
    }

    @Test func aPendingQuestionAsks() {
        let s = Self.derive(
            Self.row(run: .waiting, active: true), pending: [Self.request("q1", .userInput, tool: "AskUserQuestion")])
        Self.expectRow(s, .waiting, .question, .waitingPermission)
        #expect(s.doingNow == "Waiting for your answer")
    }

    @Test func aUsageLimitThatResetsLaterIsUsageLimited() {
        let s = Self.derive(Self.row(
            run: .failed, error: .usageLimit, resetAt: "2026-12-08T23:00:00.000Z",
            completedAt: "2026-12-08T20:00:08.000Z"))
        Self.expectRow(s, .waiting, nil, .usageLimited)
        #expect(s.usageLimitResetsAt == RuntimeSessionStatus.parseTimestamp("2026-12-08T23:00:00.000Z"))
        #expect(s.lastErrorClass == .usageLimit)
        #expect(s.doingNow == nil)
    }

    @Test func anActiveRunIsWorking() {
        let s = Self.derive(Self.row(run: .running, active: true, doingNow: "Running swift", subagents: 0))
        Self.expectRow(s, .working, nil, .working)
        #expect(s.doingNow == "Running swift")
        #expect(s.workingSince == "2026-12-08T20:00:00.000Z")
        #expect(s.runnerIsLive)
    }

    @Test func aCompletedRunIsDone() {
        let s = Self.derive(Self.row(run: .completed, completedAt: "2026-12-08T20:00:08.000Z"))
        Self.expectRow(s, .done, nil, .idle)
        #expect(s.doingNow == nil)
        #expect(s.workingSince == nil)
        #expect(s.latestRunCompletedAt == "2026-12-08T20:00:08.000Z")
    }

    @Test(arguments: [
        AgentFailureClass.providerError, .transportError, .permissionError, .validationError, .unclassified,
    ])
    func aFailedRunWaitsAtTheIdlePrompt(_ failure: AgentFailureClass) {
        let s = Self.derive(Self.row(run: .failed, error: failure, completedAt: "2026-12-08T20:00:08.000Z"))
        Self.expectRow(s, .waiting, nil, .idle)
        #expect(s.lastErrorClass == failure)
    }

    @Test(arguments: [AgentRunStatus.interrupted, .cancelled])
    func anInterruptedOrCancelledRunIsIdle(_ run: AgentRunStatus) {
        Self.expectRow(Self.derive(Self.row(run: run, completedAt: "2026-12-08T20:00:08.000Z")), .idle, nil, .idle)
    }

    @Test func noRunYetIsIdle() {
        Self.expectRow(Self.derive(nil), .idle, nil, .idle)
        Self.expectRow(Self.derive(Self.row()), .idle, nil, .idle)
    }

    // MARK: - Background work (crow#1696)

    @Test(arguments: [AgentTaskKind.shell, .subagent, .workflow, .other])
    func backgroundWorkKeepsACompletedRunWorking(_ kind: AgentTaskKind) {
        let s = Self.derive(Self.row(
            run: .completed, doingNow: "1 background command: make", subagents: kind == .subagent ? 1 : 0,
            background: [kind, .monitor], completedAt: "2026-12-08T20:00:08.000Z"))
        // Working, and ready for input: no run is active, so a message starts one.
        Self.expectRow(s, .working, nil, .idle)
        #expect(s.workingInBackground)
        #expect(s.doingNow == "1 background command: make")
        #expect(s.workingSince == "2026-12-08T20:00:00.000Z")
        #expect(s.backgroundTasks.map(\.kind) == [kind, .monitor])
        #expect(s.latestRunStatus == .completed)
        #expect(s.latestRunCompletedAt == "2026-12-08T20:00:08.000Z")
        // No completion to flag until the last one ends.
        #expect(!s.unseenCompletion(since: RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:01.000Z")!))
    }

    @Test func aMonitorAloneLetsTheRunReadDone() {
        let s = Self.derive(Self.row(run: .completed, background: [.monitor], completedAt: "2026-12-08T20:00:08.000Z"))
        Self.expectRow(s, .done, nil, .idle)
        #expect(s.doingNow == nil)
        #expect(s.workingSince == nil)
        // Still listed: it runs.
        #expect(s.backgroundTasks.map(\.kind) == [.monitor])
        #expect(s.unseenCompletion(since: RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:01.000Z")!))
    }

    @Test func backgroundWorkYieldsToWhatNeedsTheOperator() {
        // A request, a gone runner and a usage limit outrank it, as they do a run.
        let approval = Self.derive(
            Self.row(run: .completed, background: [.shell]), pending: [Self.request("r1", .command)])
        Self.expectRow(approval, .waiting, .permissionPrompt, .waitingPermission)
        Self.expectRow(Self.derive(.gone, Self.row(run: .completed, background: [.shell])), .idle, nil, .exited)
        let limited = Self.derive(Self.row(
            run: .failed, background: [.shell], error: .usageLimit, resetAt: "2026-12-08T21:00:00.000Z"))
        Self.expectRow(limited, .waiting, nil, .usageLimited)
        // A failed run needs the operator, whatever runs on.
        let failed = Self.derive(Self.row(run: .failed, background: [.shell], error: .providerError))
        Self.expectRow(failed, .waiting, nil, .idle)
        #expect(failed.workingSince == nil)
        #expect(failed.backgroundTasks.map(\.kind) == [.shell])
        // An interrupted run leaves its background work running, and working.
        Self.expectRow(Self.derive(Self.row(run: .interrupted, background: [.subagent])), .working, nil, .idle)
    }

    @Test func aRunActiveBesideBackgroundWorkReadsAsARun() {
        let s = Self.derive(Self.row(run: .running, active: true, background: [.shell]))
        Self.expectRow(s, .working, nil, .working)
        #expect(!s.workingInBackground)
    }

    @Test func whenTheLastTaskEndsTheSessionReadsAsTheRunsEnd() {
        let t0 = Self.now
        let seen = t0.addingTimeInterval(-60)
        let background = RuntimeSessionStatus.publish(
            Self.derive(Self.row(
                run: .completed, doingNow: "1 background command: make", background: [.shell],
                completedAt: "2026-12-08T20:00:08.000Z"), now: t0),
            previous: nil, now: t0)
        Self.expectRow(background, .working, nil, .idle)
        #expect(!background.unseenCompletion(since: seen))

        // The command ended. Claude Code wakes the agent to read it, so working
        // holds for the wake's run, longer than after a run; the agent is
        // still at its prompt.
        let done = Self.row(run: .completed, completedAt: "2026-12-08T20:00:08.000Z")
        let held = RuntimeSessionStatus.publish(Self.derive(done, now: t0), previous: background, now: t0)
        Self.expectRow(held, .working, nil, .idle)
        #expect(held.doingNow == "1 background command: make")
        #expect(held.holdingWorkingUntil == t0.addingTimeInterval(RuntimeSessionStatus.backgroundExitHold))
        #expect(!held.unseenCompletion(since: seen))

        // Past the run's own hold, the background one stands.
        let t2 = t0.addingTimeInterval(RuntimeSessionStatus.workingExitHold)
        let still = RuntimeSessionStatus.publish(Self.derive(done, now: t2), previous: held, now: t2)
        Self.expectRow(still, .working, nil, .idle)
        #expect(!still.unseenCompletion(since: seen))

        let t5 = t0.addingTimeInterval(RuntimeSessionStatus.backgroundExitHold)
        let published = RuntimeSessionStatus.publish(Self.derive(done, now: t5), previous: still, now: t5)
        Self.expectRow(published, .done, nil, .idle)
        #expect(published.unseenCompletion(since: seen))
    }

    @Test func theRunTheAgentIsWokenWithContinuesTheStretch() {
        let t0 = Self.now
        let background = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .completed, background: [.shell], completedAt: "2026-12-08T20:00:08.000Z"),
                        now: t0),
            previous: nil, now: t0)
        let done = Self.row(run: .completed, completedAt: "2026-12-08T20:00:08.000Z")
        let held = RuntimeSessionStatus.publish(Self.derive(done, now: t0), previous: background, now: t0)

        // The wake's run starts 4 s later, inside the hold: one stretch, never done.
        let t4 = t0.addingTimeInterval(4)
        let woken = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .running, active: true, startedAt: "2026-12-08T20:00:00.000Z"), now: t4),
            previous: held, now: t4)
        Self.expectRow(woken, .working, nil, .working)
        #expect(woken.workingSince == "2026-12-08T20:00:00.000Z")
        #expect(woken.holdingWorkingUntil == nil)
    }

    @Test func aRunEndingBesideBackgroundWorkIsReadyForInputAfterTheRunsHold() {
        let t0 = Self.now
        let running = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .running, active: true, background: [.shell]), now: t0),
            previous: nil, now: t0)
        Self.expectRow(running, .working, nil, .working)

        // The run ended with the command still running: working throughout,
        // and agent_state stays working for the run's hold, as it would with
        // nothing in the background, so a queued message's run reads as one.
        let after = Self.row(run: .completed, background: [.shell], completedAt: "2026-12-08T20:00:10.000Z")
        let held = RuntimeSessionStatus.publish(Self.derive(after, now: t0), previous: running, now: t0)
        Self.expectRow(held, .working, nil, .working)
        #expect(held.holdingWorkingUntil == t0.addingTimeInterval(RuntimeSessionStatus.workingExitHold))
        #expect(!held.unseenCompletion(since: t0.addingTimeInterval(-60)))

        let t1 = t0.addingTimeInterval(1)
        Self.expectRow(
            RuntimeSessionStatus.publish(Self.derive(after, now: t1), previous: held, now: t1), .working, nil, .working)

        // Then the agent is at its prompt: `crow send --wait-ready` and
        // `crow wait --until idle` go ahead while the command runs on.
        let t2 = t0.addingTimeInterval(RuntimeSessionStatus.workingExitHold)
        let ready = RuntimeSessionStatus.publish(Self.derive(after, now: t2), previous: held, now: t2)
        Self.expectRow(ready, .working, nil, .idle)
        #expect(ready.holdingWorkingUntil == nil)
        #expect(ready.workingInBackground)

        // The command ending inside the run's hold starts the background hold,
        // and the agent is at its prompt through it.
        let done = Self.row(run: .completed, completedAt: "2026-12-08T20:00:10.000Z")
        let ended = RuntimeSessionStatus.publish(Self.derive(done, now: t1), previous: held, now: t1)
        Self.expectRow(ended, .working, nil, .idle)
        #expect(ended.holdingWorkingUntil == t1.addingTimeInterval(RuntimeSessionStatus.backgroundExitHold))
        let t3 = t1.addingTimeInterval(2)
        Self.expectRow(
            RuntimeSessionStatus.publish(Self.derive(done, now: t3), previous: ended, now: t3), .working, nil, .idle)
    }

    // MARK: - Order between rows

    @Test func anApprovalPendingDuringAUsageLimitNoticeStillWaitsForPermission() {
        let s = Self.derive(
            Self.row(run: .failed, error: .usageLimit, resetAt: "2026-12-08T23:00:00.000Z"),
            pending: [Self.request("r1", .command)])
        Self.expectRow(s, .waiting, .permissionPrompt, .waitingPermission)
    }

    @Test func aGoneOrStartingRunnerOutranksAPendingRequest() {
        let pending = [Self.request("r1", .command)]
        let gone = Self.derive(.gone, Self.row(run: .waiting, active: true), pending: pending)
        Self.expectRow(gone, .idle, nil, .exited)
        // The request is still reported: it is what the store holds.
        #expect(gone.pendingRequest?.requestID == "r1")
        Self.expectRow(Self.derive(.starting, Self.row(), pending: pending), .idle, nil, .starting)
    }

    @Test func aRunActiveDespiteAnOldUsageLimitIsWorking() {
        let s = Self.derive(Self.row(
            run: .running, active: true, doingNow: "Thinking", error: .usageLimit,
            resetAt: "2026-12-08T23:00:00.000Z"))
        Self.expectRow(s, .working, nil, .working)
    }

    @Test func aUsageLimitThatAlreadyResetIsAFailedRun() {
        let s = Self.derive(Self.row(run: .failed, error: .usageLimit, resetAt: "2026-12-08T19:00:00.000Z"))
        Self.expectRow(s, .waiting, nil, .idle)
        #expect(s.usageLimitResetsAt == nil)
        // No reset time at all reads the same.
        Self.expectRow(Self.derive(Self.row(run: .failed, error: .usageLimit)), .waiting, nil, .idle)
    }

    @Test func approvalsSortAheadOfQuestionsAndNewerAheadOfOlder() {
        let olderApproval = Self.request("a-old", .command, at: "2026-12-08T20:00:01.000Z")
        let newerApproval = Self.request("a-new", .fileChange, at: "2026-12-08T20:00:05.000Z", tool: "Edit")
        let newestQuestion = Self.request("q-new", .userInput, at: "2026-12-08T20:00:09.000Z")
        let s = Self.derive(
            Self.row(run: .waiting, active: true), pending: [newestQuestion, olderApproval, newerApproval])
        #expect(s.pendingRequest?.requestID == "a-new")
        #expect(s.attention == .permissionPrompt)
        #expect(s.doingNow == "Waiting for approval: Edit")
        #expect(RuntimeSessionStatus.orderedPending([newestQuestion, olderApproval, newerApproval])
            .map(\.requestID) == ["a-new", "a-old", "q-new"])
        // Two questions: the newer one.
        let olderQuestion = Self.request("q-old", .userInput, at: "2026-12-08T20:00:02.000Z")
        #expect(Self.derive(Self.row(run: .waiting, active: true), pending: [olderQuestion, newestQuestion])
            .pendingRequest?.requestID == "q-new")
    }

    @Test func theFirstRequestIsTheOneTheStatusRowNames() {
        // Same kind, same time: only the order they were stored in tells them
        // apart. The store hands them over in the projection's order, and
        // both readers must name the same first one.
        let at = "2026-12-08T20:00:04.000Z"
        let stored = [
            AgentRequestProjection(request: Self.request("a-1", .command, at: at), createdSessionSeq: 1, updatedSessionSeq: 1),
            AgentRequestProjection(request: Self.request("a-2", .command, at: at), createdSessionSeq: 2, updatedSessionSeq: 2),
            AgentRequestProjection(request: Self.request("q-1", .userInput, at: "2026-12-08T20:00:09.000Z"),
                                   createdSessionSeq: 3, updatedSessionSeq: 3),
        ]
        let projected = AgentProjection.orderedPending(stored).map(\.request)
        #expect(projected.map(\.requestID) == ["a-2", "a-1", "q-1"])
        #expect(RuntimeSessionStatus.orderedPending(projected).map(\.requestID) == ["a-2", "a-1", "q-1"])
    }

    @Test func resolvedRequestsAreIgnored() {
        var resolved = Self.request("r1", .command)
        resolved.status = .resolved
        Self.expectRow(
            Self.derive(Self.row(run: .running, active: true), pending: [resolved]), .working, nil, .working)
    }

    // MARK: - The hold before leaving working

    @Test func leavingWorkingWaitsTwoSecondsAfterTheRunEnds() {
        let t0 = Self.now
        let working = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .running, active: true, doingNow: "Running swift"), now: t0),
            previous: nil, now: t0)
        #expect(working.activity == .working)

        // The run completes: still working, until t0 + 2 s.
        let done = Self.row(run: .completed, completedAt: "2026-12-08T20:00:10.000Z")
        let held = RuntimeSessionStatus.publish(Self.derive(done, now: t0), previous: working, now: t0)
        Self.expectRow(held, .working, nil, .working)
        #expect(held.holdingWorkingUntil == t0.addingTimeInterval(2))
        #expect(held.doingNow == "Running swift")
        #expect(held.workingSince == working.workingSince)
        #expect(!held.unseenCompletion(since: t0.addingTimeInterval(-60)))

        // A later batch inside the hold keeps the same deadline.
        let t1 = t0.addingTimeInterval(1.5)
        let stillHeld = RuntimeSessionStatus.publish(Self.derive(done, now: t1), previous: held, now: t1)
        #expect(stillHeld.activity == .working)
        #expect(stillHeld.holdingWorkingUntil == t0.addingTimeInterval(2))

        // At the deadline it is published as it is.
        let t2 = t0.addingTimeInterval(2)
        let published = RuntimeSessionStatus.publish(Self.derive(done, now: t2), previous: stillHeld, now: t2)
        Self.expectRow(published, .done, nil, .idle)
        #expect(published.holdingWorkingUntil == nil)
        #expect(published.unseenCompletion(since: t0.addingTimeInterval(-60)))
    }

    @Test func aRunStartingInsideTheHoldNeverDropsWorking() {
        let t0 = Self.now
        let first = Self.row(run: .running, active: true, doingNow: "Running swift",
                             startedAt: "2026-12-08T19:59:00.000Z")
        let working = RuntimeSessionStatus.publish(Self.derive(first, now: t0), previous: nil, now: t0)
        let held = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .completed, completedAt: "2026-12-08T20:00:10.000Z"), now: t0),
            previous: working, now: t0)
        #expect(held.activity == .working)

        // A queued message starts the next run 0.5 s later.
        let t1 = t0.addingTimeInterval(0.5)
        let next = Self.row(run: .running, active: true, doingNow: "Thinking", startedAt: "2026-12-08T20:00:10.500Z")
        let resumed = RuntimeSessionStatus.publish(Self.derive(next, now: t1), previous: held, now: t1)
        Self.expectRow(resumed, .working, nil, .working)
        #expect(resumed.holdingWorkingUntil == nil)
        #expect(resumed.doingNow == "Thinking")
        // One working stretch, one start.
        #expect(resumed.workingSince == "2026-12-08T19:59:00.000Z")

        // The hold's wake-up finds it working: nothing to publish but working.
        let t2 = t0.addingTimeInterval(2)
        let later = RuntimeSessionStatus.publish(Self.derive(next, now: t2), previous: resumed, now: t2)
        #expect(later.activity == .working)
    }

    @Test func aPendingRequestExitedAndUsageLimitedArePublishedAtOnce() {
        let t0 = Self.now
        let working = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .running, active: true), now: t0), previous: nil, now: t0)

        let asked = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .waiting, active: true), pending: [Self.request("r1", .command)], now: t0),
            previous: working, now: t0)
        Self.expectRow(asked, .waiting, .permissionPrompt, .waitingPermission)
        #expect(asked.holdingWorkingUntil == nil)

        let exited = RuntimeSessionStatus.publish(
            Self.derive(.gone, Self.row(run: .running, active: true), now: t0), previous: working, now: t0)
        Self.expectRow(exited, .idle, nil, .exited)

        let limited = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .failed, error: .usageLimit, resetAt: "2026-12-08T23:00:00.000Z"), now: t0),
            previous: working, now: t0)
        Self.expectRow(limited, .waiting, nil, .usageLimited)
    }

    @Test func aFailedRunIsPublishedAtOnce() {
        // A failed run needs the operator (#1627): it reads `waiting` at once,
        // with nothing held.
        let t0 = Self.now
        let working = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .running, active: true, doingNow: "Running swift"), now: t0),
            previous: nil, now: t0)
        let failed = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .failed, error: .providerError, completedAt: "2026-12-08T20:00:10.000Z"), now: t0),
            previous: working, now: t0)
        Self.expectRow(failed, .waiting, nil, .idle)
        #expect(failed.holdingWorkingUntil == nil)
        #expect(failed.workingSince == nil)
        #expect(failed.lastErrorClass == .providerError)

        // A queued message that starts the next run afterwards reads working
        // again, from its own start.
        let t1 = t0.addingTimeInterval(0.5)
        let next = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .running, active: true, error: .providerError,
                                 startedAt: "2026-12-08T20:00:10.500Z"), now: t1),
            previous: failed, now: t1)
        Self.expectRow(next, .working, nil, .working)
        #expect(next.workingSince == "2026-12-08T20:00:10.500Z")

        // An interrupted run is still held, like a completed one.
        let interrupted = RuntimeSessionStatus.publish(
            Self.derive(Self.row(run: .interrupted, completedAt: "2026-12-08T20:00:10.000Z"), now: t0),
            previous: working, now: t0)
        #expect(interrupted.activity == .working)
        #expect(interrupted.holdingWorkingUntil == t0.addingTimeInterval(2))
    }

    @Test func nothingIsHeldWithoutAPublishedWorking() {
        // A cold load (nothing published yet) or a session that wasn't
        // working publishes the derived status as it is.
        let done = Self.derive(Self.row(run: .completed, completedAt: "2026-12-08T20:00:08.000Z"))
        #expect(RuntimeSessionStatus.publish(done, previous: nil, now: Self.now) == done)
        let idle = Self.derive(Self.row())
        #expect(RuntimeSessionStatus.publish(done, previous: idle, now: Self.now) == done)
    }

    // MARK: - Unseen completion

    @Test func unseenCompletionNeedsACompletedRunAfterTheLastVisit() {
        let completed = Self.derive(Self.row(run: .completed, completedAt: "2026-12-08T20:00:08.000Z"))
        let before = RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:01.000Z")!
        let after = RuntimeSessionStatus.parseTimestamp("2026-12-08T20:00:09.000Z")!
        #expect(completed.unseenCompletion(since: before))
        #expect(!completed.unseenCompletion(since: after))
        for run in [AgentRunStatus.interrupted, .cancelled, .failed] {
            let ended = Self.derive(Self.row(run: run, completedAt: "2026-12-08T20:00:08.000Z"))
            #expect(!ended.unseenCompletion(since: before), "\(run.rawValue)")
        }
        // A completion is still unseen after the runner exits.
        let exited = Self.derive(.gone, Self.row(run: .completed, completedAt: "2026-12-08T20:00:08.000Z"))
        #expect(exited.unseenCompletion(since: before))
    }

    // MARK: - Doing now, from the projections

    static func line(_ state: AgentSessionStatus, pending: [AgentRuntimeRequest]) -> String? {
        RuntimeSessionStatus.derive(.init(runner: .live, status: state, pendingRequests: pending), now: now).doingNow
    }

    static func doingNow(_ bodies: AgentRuntimeEventBody...) -> String? {
        var state = AgentProjectionState(sessionID: session)
        let all = [AgentRuntimeEventBody.turnStarted(AgentRuntimeTurnStarted(turnID: "turn:t1", status: .running))]
            + bodies
        AgentProjection.apply(
            all.map { AgentRuntimeEvent(sessionID: session, at: "2026-12-08T20:00:01.000Z", body: $0) }, to: &state)
        return line(state.status, pending: state.pendingRequests)
    }

    static func tool(
        _ name: String, _ kind: AgentToolKind, _ input: AgentRuntimeJSON? = nil, id: String = "item:tool",
        parent: String? = nil
    ) -> AgentRuntimeEventBody {
        .itemUpserted(AgentRuntimeItem(
            itemID: id, turnID: "turn:t1", parentItemID: parent, kind: .toolCall, status: .running,
            toolName: name, toolKind: kind, input: input))
    }

    @Test(arguments: [
        ("Bash", AgentToolKind.command, "command", "GH_TOKEN=secret /usr/bin/gh pr view 12 --json body", "Running gh"),
        ("Edit", .fileChange, "file_path", "/Users/x/crow/Packages/CrowCore/Session.swift", "Editing Session.swift"),
        ("Write", .fileChange, "file_path", "/tmp/notes/out.md", "Editing out.md"),
        ("MultiEdit", .fileChange, "file_path", "/a/b/AppState.swift", "Editing AppState.swift"),
        ("NotebookEdit", .fileChange, "notebook_path", "/a/b/analysis.ipynb", "Editing analysis.ipynb"),
        ("Read", .fileRead, "file_path", "/a/b/README.md", "Reading README.md"),
        ("Grep", .search, "pattern", "secret", "Searching"),
        ("Glob", .search, "pattern", "**/*.swift", "Searching"),
        ("WebFetch", .web, "url", "https://docs.example.com/a/b?token=abc", "Fetching docs.example.com"),
        ("WebSearch", .web, "query", "swift testing", "Searching the web"),
        ("mcp__corveil__ontology_search", .mcp, "query", "x", "corveil: ontology_search"),
    ] as [(String, AgentToolKind, String, String, String)])
    func doingNowNamesTheToolNotItsArguments(
        _ name: String, _ kind: AgentToolKind, _ key: String, _ value: String, _ expected: String
    ) {
        let line = Self.doingNow(Self.tool(name, kind, .object([key: .string(value)])))
        #expect(line == expected)
        #expect(!(line ?? "").contains("secret"))
        #expect(!(line ?? "").contains("token"))
    }

    // Codex's tools (codex-events.mjs) read by their kind, as Claude's do
    // (crow#1873).
    @Test(arguments: [
        ("shell", AgentToolKind.command, "command", "GH_TOKEN=secret /usr/bin/gh pr view 12 --json body", "Running gh"),
        ("apply_patch", .fileChange, "file_path", "/home/x/acme-api/src/slug.ts", "Editing slug.ts"),
        ("view_image", .fileRead, "file_path", "/home/x/acme-api/diagram.png", "Reading diagram.png"),
        ("web_search", .web, "query", "node lts schedule", "Searching the web"),
        ("web_search", .web, "url", "https://nodejs.org/en/about/previous-releases?token=abc", "Fetching nodejs.org"),
        ("mcp__linear__get_issue", .mcp, "id", "CROW-12", "linear: get_issue"),
        ("ontology__search", .mcp, "query", "secret", "ontology: search"),
        ("lookup", .mcp, "query", "secret", "Using lookup"),
        ("spawn_agent", .task, "description", "todo_count", "Running 1 subagent"),
        ("wait", .other, "agents", "a", "Using wait"),
    ] as [(String, AgentToolKind, String, String, String)])
    func doingNowReadsCodexToolsByKind(
        _ name: String, _ kind: AgentToolKind, _ key: String, _ value: String, _ expected: String
    ) {
        let line = Self.doingNow(Self.tool(name, kind, .object([key: .string(value)])))
        #expect(line == expected)
        #expect(!(line ?? "").contains("secret"))
        #expect(!(line ?? "").contains("token"))
    }

    @Test func doingNowGivesAnItemWithoutAKindItsClaudeToolsKind() {
        let bash = AgentRuntimeEventBody.itemUpserted(AgentRuntimeItem(
            itemID: "item:b", turnID: "turn:t1", kind: .toolCall, status: .running,
            toolName: "Bash", input: .object(["command": .string("swift test")])))
        #expect(Self.doingNow(bash) == "Running swift")
    }

    @Test func doingNowCountsRunningSubagents() {
        #expect(Self.doingNow(Self.tool("Task", .task, id: "item:a")) == "Running 1 subagent")
        #expect(Self.doingNow(Self.tool("Task", .task, id: "item:a"), Self.tool("Task", .task, id: "item:b"))
            == "Running 2 subagents")
    }

    @Test func doingNowFollowsTheTaskListsInProgressItem() {
        let todos = AgentRuntimeEventBody.itemUpserted(AgentRuntimeItem(
            itemID: "item:todos", turnID: "turn:t1", kind: .todoList, status: .running,
            todos: [
                AgentRuntimeTodo(content: "Write the tests", status: .completed, activeForm: "Writing the tests"),
                AgentRuntimeTodo(content: "Wire the RPC", status: .inProgress, activeForm: "Wiring the RPC"),
            ]))
        let write = AgentRuntimeEventBody.itemUpserted(AgentRuntimeItem(
            itemID: "item:tw", turnID: "turn:t1", kind: .toolCall, status: .running,
            toolName: "TodoWrite", toolKind: .other))
        #expect(Self.doingNow(todos, write) == "Wiring the RPC")
    }

    @Test func doingNowSaysThinkingAndWriting() {
        #expect(Self.doingNow(.itemDelta(AgentRuntimeItemDelta(
            itemID: "item:r", turnID: "turn:t1", stream: .thinking, text: "hm"))) == "Thinking")
        #expect(Self.doingNow(.itemDelta(AgentRuntimeItemDelta(
            itemID: "item:m", turnID: "turn:t1", stream: .text, text: "Here"))) == "Writing")
    }

    @Test func doingNowNamesWhatAPendingRequestWaitsFor() {
        let approval = AgentRuntimeEventBody.requestOpened(Self.request("r1", .command, tool: "Bash"))
        #expect(Self.doingNow(Self.tool("Bash", .command), approval) == "Waiting for approval: Bash")
        let question = AgentRuntimeEventBody.requestOpened(Self.request("q1", .userInput, tool: "AskUserQuestion"))
        #expect(Self.doingNow(question) == "Waiting for your answer")
    }

    @Test func doingNowIsCappedAndNullWhenNotWorkingOrWaiting() {
        let long = "mcp__server__" + String(repeating: "x", count: 300)
        #expect(Self.doingNow(Self.tool(long, .mcp))?.count == AgentProjection.maxDoingNowLength)
        #expect(Self.derive(Self.row(run: .completed, doingNow: "stale")).doingNow == nil)
        #expect(Self.derive(Self.row(run: .failed, error: .providerError)).doingNow == nil)
        #expect(Self.derive(.gone, Self.row(run: .running, active: true, doingNow: "Running swift")).doingNow == nil)
    }
}
