import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// CROW-1602: a direct **Merge PR** shows in the daemon's PR status at once,
/// not on the next 60s board poll. Without it every client that didn't make
/// the click (a reload, another tab, the desktop window, a phone) renders a
/// live **Merge PR** from the pre-merge status. The coordinator and the
/// tracker share one `AppState` here, as they do in `crowd`, so these drive
/// the real handoff: the merge leaves a `PendingMergedPR` mark, and the poll
/// holds the merged status over pre-merge data until a fetch confirms it.
@Suite("Direct Merge PR updates the PR status at once (CROW-1602)")
@MainActor
struct DirectMergePRStatusTests {
    typealias Host = QuickActionDirectMergeTests.Host

    static let prURL = "https://github.com/acme/app/pull/7"
    static let otherPRURL = "https://github.com/acme/app/pull/8"

    final class Pushes { var count = 0 }

    struct Fixture {
        let appState: AppState
        let sessionID: UUID
        let host: Host
        let coordinator: AutoRespondCoordinator
        let tracker: IssueTracker
        let pushes: Pushes
    }

    /// A session whose PR the last poll showed ready to merge.
    func fixture(seedStatus: Bool = true) -> Fixture {
        let appState = AppState()
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "PR #7", url: Self.prURL, linkType: .pr)]
        if seedStatus {
            appState.prStatus[session.id] = IssueTracker.buildPRStatus(from: Self.record(state: "OPEN"))
        }
        let host = Host()
        let pushes = Pushes()
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(shellRunner: host),
            settingsProvider: { AutoRespondSettings() },
            delivery: .init(canSend: { _ in false }, deliver: { _, _ in }, paneCommand: { _ in nil }))
        coordinator.onPRStatusChanged = { pushes.count += 1 }
        let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-direct-merge-status-\(UUID().uuidString)"))
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: store)
        return Fixture(appState: appState, sessionID: session.id, host: host,
                       coordinator: coordinator, tracker: tracker, pushes: pushes)
    }

    /// The board's record for the PR. `OPEN` is what a poll that started
    /// before the merge carries; `MERGED` is the stale-PR follow-up catching up.
    static func record(state: String, url: String = prURL, number: Int = 7) -> PRRecord {
        PRRecord(
            number: number, url: url, state: state,
            mergeable: state == "OPEN" ? "MERGEABLE" : "UNKNOWN",
            mergeStateStatus: state == "OPEN" ? "CLEAN" : "UNKNOWN",
            reviewDecision: "APPROVED", isDraft: false,
            headRefName: "feature/x", headRefOid: Host.head, baseRefName: "main",
            repoNameWithOwner: "acme/app", labels: [LabelInfo(name: "crow:merge", color: "0E8A16")],
            linkedIssueReferences: [], checksState: "SUCCESS", failedCheckNames: [],
            latestReviewStates: ["APPROVED"])
    }

    func merge(_ f: Fixture) async {
        let result = await f.coordinator.mergePRDirectly(sessionID: f.sessionID, expectedHeadSha: Host.head)
        #expect(result.isMerged, "\(result)")
    }

    // MARK: - The merge

    @Test("A merge marks the PR merged before returning, and pushes it once")
    func mergeMarksStatusMerged() async {
        let f = fixture()
        #expect(f.appState.prStatus[f.sessionID]?.isReadyToMerge == true, "precondition: Merge PR was live")

        await merge(f)

        let status = f.appState.prStatus[f.sessionID]
        #expect(status?.isMerged == true)
        #expect(status?.isReadyToMerge == false, "ready_to_merge drives the button")
        #expect(status?.isOpen == false)
        #expect(status?.headSha == Host.head)
        #expect(status?.hasMergeLabel == true, "the rest of the last poll's status is kept")
        #expect(f.appState.pendingMergedPRs[f.sessionID]?.prURL == Self.prURL)
        #expect(f.pushes.count == 1)
    }

    @Test("No poll has seen the PR yet: the merge still reads merged")
    func mergeWithNoStatusYet() async {
        let f = fixture(seedStatus: false)
        await merge(f)
        let status = f.appState.prStatus[f.sessionID]
        #expect(status?.isMerged == true)
        #expect(status?.isReadyToMerge == false)
        #expect(f.appState.pendingMergedPRs[f.sessionID] != nil)
    }

    @Test("A refusal, a failed merge or a branch update leaves the status alone")
    func nonMergesLeaveStatusAlone() async {
        let f = fixture()
        let before = f.appState.prStatus[f.sessionID]

        f.host.snapshot["reviewDecision"] = "REVIEW_REQUIRED"
        _ = await f.coordinator.mergePRDirectly(sessionID: f.sessionID, expectedHeadSha: nil)

        f.host.snapshot = Host.green()
        f.host.mergeError = ShellRunnerError.nonZeroExit(exitCode: 1, output: "merge failed")
        _ = await f.coordinator.mergePRDirectly(sessionID: f.sessionID, expectedHeadSha: nil)

        f.host.mergeError = nil
        f.host.snapshot["mergeStateStatus"] = "BEHIND"
        let updating = await f.coordinator.mergePRDirectly(sessionID: f.sessionID, expectedHeadSha: nil)
        #expect(updating == .branchUpdating(prNumber: 7))

        #expect(f.appState.prStatus[f.sessionID] == before)
        #expect(f.appState.pendingMergedPRs.isEmpty)
        #expect(f.pushes.count == 0)
    }

    // MARK: - The poll

    @Test("A poll that started before the merge can't put Merge PR back")
    func inFlightPollDoesNotRevert() async {
        let f = fixture()
        await merge(f)

        f.tracker.applyPRStatuses(viewerPRs: [Self.record(state: "OPEN")])

        let status = f.appState.prStatus[f.sessionID]
        #expect(status?.isMerged == true)
        #expect(status?.isReadyToMerge == false)
        #expect(status?.isOpen == false)
        #expect(f.appState.pendingMergedPRs[f.sessionID] != nil, "held until a fetch confirms the merge")
        #expect(f.tracker.previousPRStatus[f.sessionID]?.isMerged == true)
    }

    @Test("A poll that confirms the merge clears the mark")
    func confirmingPollClearsMark() async {
        let f = fixture()
        await merge(f)

        f.tracker.applyPRStatuses(viewerPRs: [Self.record(state: "OPEN")])
        f.tracker.applyPRStatuses(viewerPRs: [Self.record(state: "MERGED")])

        #expect(f.appState.prStatus[f.sessionID]?.isMerged == true)
        #expect(f.appState.pendingMergedPRs[f.sessionID] == nil)
    }

    @Test("A poll that doesn't carry the PR keeps the merged status and the mark")
    func pollWithoutThePRKeepsBoth() async {
        let f = fixture()
        await merge(f)

        f.tracker.applyPRStatuses(viewerPRs: [Self.record(state: "OPEN", url: Self.otherPRURL, number: 8)])

        #expect(f.appState.prStatus[f.sessionID]?.isMerged == true)
        #expect(f.appState.pendingMergedPRs[f.sessionID] != nil)
    }

    @Test("An open record after the hold window wins: it came from a poll that started after the merge")
    func openRecordAfterWindowWins() {
        let f = fixture()
        f.appState.prStatus[f.sessionID]?.mergeable = .merged
        f.appState.pendingMergedPRs[f.sessionID] = PendingMergedPR(
            prURL: Self.prURL, mergedAt: Date().addingTimeInterval(-PendingMergedPR.holdWindow - 1))

        f.tracker.applyPRStatuses(viewerPRs: [Self.record(state: "OPEN")])

        #expect(f.appState.prStatus[f.sessionID]?.isReadyToMerge == true)
        #expect(f.appState.pendingMergedPRs[f.sessionID] == nil)
    }

    @Test("A PR that comes back closed without a merge shows closed")
    func closedRecordWins() async {
        let f = fixture()
        await merge(f)

        f.tracker.applyPRStatuses(viewerPRs: [Self.record(state: "CLOSED")])

        let status = f.appState.prStatus[f.sessionID]
        #expect(status?.isMerged == false)
        #expect(status?.isOpen == false)
        #expect(f.appState.pendingMergedPRs[f.sessionID] == nil)
    }

    @Test("A session relinked to another PR shows that PR and drops the mark")
    func relinkedSessionDropsMark() async {
        let f = fixture()
        await merge(f)
        f.appState.links[f.sessionID] = [SessionLink(
            sessionID: f.sessionID, label: "PR #8", url: Self.otherPRURL, linkType: .pr)]

        f.tracker.applyPRStatuses(viewerPRs: [Self.record(state: "OPEN", url: Self.otherPRURL, number: 8)])

        #expect(f.appState.prStatus[f.sessionID]?.isReadyToMerge == true)
        #expect(f.appState.pendingMergedPRs[f.sessionID] == nil)
    }

    @Test("Marks for deleted sessions, and expired marks whose PR wasn't fetched, are pruned")
    func marksArePruned() {
        let f = fixture()
        let ghost = UUID()
        f.appState.pendingMergedPRs[ghost] = PendingMergedPR(prURL: Self.otherPRURL, mergedAt: Date())
        f.appState.prStatus[f.sessionID]?.mergeable = .merged
        f.appState.pendingMergedPRs[f.sessionID] = PendingMergedPR(
            prURL: Self.prURL, mergedAt: Date().addingTimeInterval(-PendingMergedPR.holdWindow - 1))

        // The payload carries neither session's PR.
        f.tracker.applyPRStatuses(viewerPRs: [Self.record(state: "OPEN", url: Self.otherPRURL, number: 8)])

        #expect(f.appState.pendingMergedPRs.isEmpty)
        #expect(f.appState.prStatus[f.sessionID]?.isMerged == true, "nothing fetched contradicts the merge")
    }
}
