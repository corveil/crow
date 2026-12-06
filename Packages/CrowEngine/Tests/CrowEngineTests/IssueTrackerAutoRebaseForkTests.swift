import Foundation
import Testing
import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// #1590: auto-rebase assumed every PR head lives on `origin`. For a PR opened
/// from a fork it doesn't, so every attempt failed its fetch, burned the retry
/// budget and raised `autoRebaseStuck` on a PR with nothing wrong with it — and
/// a fork PR it *could* reach was force-pushed whenever `main` moved, restarting
/// the upstream project's CI each time.
///
/// Sessions use `provider = .jira` and have no worktree, so a dispatched
/// `attemptRebase` can only log `skipped:no-usable-worktree`: it never runs git
/// or `gh`. Whether a poll *dispatched* is read off `autoRebaseInFlight`, which
/// `applyAutoRebase` sets synchronously before the `Task` starts.
@Suite("Auto-rebase of fork PRs (#1590)")
@MainActor
struct IssueTrackerAutoRebaseForkTests {
    private static let prURL = "https://github.com/BerriAI/litellm/pull/56607"
    private static let head = "f00dfeed"

    private static func forkPR(
        mergeable: String = "MERGEABLE",
        mergeStateStatus: String = "BLOCKED",
        isCrossRepository: Bool = true,
        headRepoNameWithOwner: String = "dgershman/litellm",
        headRepoURL: String = "https://github.com/dgershman/litellm",
        head: String = head
    ) -> PRRecord {
        PRRecord(
            number: 56607, url: prURL, state: "OPEN",
            mergeable: mergeable, mergeStateStatus: mergeStateStatus,
            headRefName: "feature/litellm-5763-corveil-logging", headRefOid: head,
            baseRefName: "main", repoNameWithOwner: "BerriAI/litellm",
            isCrossRepository: isCrossRepository,
            headRepoNameWithOwner: headRepoNameWithOwner,
            headRepoURL: headRepoURL)
    }

    @MainActor
    private final class Harness {
        let state = AppState()
        let tracker: IssueTracker
        let session: Session
        var stuckEvents: [AutoRebaseState] = []

        init() {
            let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-1590-\(UUID().uuidString)"))
            var session = Session(name: "litellm-5763", kind: .work)
            session.provider = .jira
            self.session = session
            state.sessions = [session]
            state.links[session.id] = [
                SessionLink(sessionID: session.id, label: "PR #56607",
                            url: IssueTrackerAutoRebaseForkTests.prURL, linkType: .pr)
            ]
            tracker = IssueTracker(appState: state, providerManager: ProviderManager(), store: store)
            tracker.autoMergeWatcherEnabledProvider = { false }
            tracker.autoRebaseAndResolveConflictsProvider = { true }
            tracker.onAutoRebaseStuck = { [unowned self] _, _, _, s in self.stuckEvents.append(s) }
        }

        func poll(_ prs: [PRRecord]) { tracker.applyPRStatuses(viewerPRs: prs) }
        var dispatched: Bool { tracker.autoRebaseInFlight.contains(IssueTrackerAutoRebaseForkTests.prURL) }
        func resetDispatch() {
            tracker.autoRebaseInFlight.removeAll()
            tracker.autoRebaseAttempted.removeAll()
        }
    }

    // MARK: - The gate (pure)

    @Test func blockedAndMergeableForkPRIsNotRebasedEvenIfMainMoved() {
        // The ticket's PR: review required + first-time-contributor workflows
        // awaiting approval. Nothing about the base requires a rebase.
        #expect(AutoRebaseController.crossRepoRebaseSkipReason(pr: Self.forkPR())
            == "fork-pr-rebase-not-required")
    }

    @Test func forkPRIsRebasedOnlyWhenGitHubSaysTheBaseRequiresIt() {
        #expect(AutoRebaseController.crossRepoRebaseSkipReason(
            pr: Self.forkPR(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY")) == nil)
        #expect(AutoRebaseController.crossRepoRebaseSkipReason(
            pr: Self.forkPR(mergeable: "MERGEABLE", mergeStateStatus: "BEHIND")) == nil)
        for status in ["BLOCKED", "DRAFT", "UNKNOWN", "UNSTABLE", "HAS_HOOKS", "DIRTY"] {
            #expect(AutoRebaseController.crossRepoRebaseSkipReason(
                pr: Self.forkPR(mergeable: "MERGEABLE", mergeStateStatus: status)) != nil,
                "fork PR in \(status)/MERGEABLE must be left alone")
            #expect(AutoRebaseController.crossRepoRebaseSkipReason(
                pr: Self.forkPR(mergeable: "UNKNOWN", mergeStateStatus: status)) != nil,
                "fork PR in \(status)/UNKNOWN must be left alone")
        }
    }

    @Test func forkPRWithNoHeadRepositoryIsSkippedNotFetchedFromOrigin() {
        // A deleted fork (GitHub's `headRepository` is null), or a GitLab fork
        // MR, whose source project only comes as an id.
        let pr = Self.forkPR(mergeable: "CONFLICTING", headRepoNameWithOwner: "", headRepoURL: "")
        #expect(AutoRebaseController.crossRepoRebaseSkipReason(pr: pr) == "fork-head-repository-unknown")
        #expect(AutoRebaseController.headRemote(for: pr) == .origin)
        // Whatever the merge state: GitLab never populates it, so a GitLab fork
        // MR is `UNKNOWN`/`UNKNOWN` and must still name the real reason.
        let gitLabShape = Self.forkPR(mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN",
                                      headRepoNameWithOwner: "", headRepoURL: "")
        #expect(AutoRebaseController.crossRepoRebaseSkipReason(pr: gitLabShape) == "fork-head-repository-unknown")
    }

    @Test func sameRepoPRsKeepTodaysPolicy() {
        for status in ["BLOCKED", "BEHIND", "DRAFT", "UNKNOWN", "DIRTY"] {
            #expect(AutoRebaseController.crossRepoRebaseSkipReason(
                pr: Self.forkPR(mergeStateStatus: status, isCrossRepository: false)) == nil)
        }
        #expect(AutoRebaseController.headRemote(for: Self.forkPR(isCrossRepository: false)) == .origin)
    }

    @Test func forkHeadRemoteCarriesTheForkURLAndThePRHead() {
        #expect(AutoRebaseController.headRemote(for: Self.forkPR()) == .fork(
            url: "https://github.com/dgershman/litellm",
            nameWithOwner: "dgershman/litellm",
            expectedOid: Self.head))
    }

    // MARK: - The watcher

    @Test func blockedForkPRIsNeverDispatchedOrAnnounced() {
        let h = Harness()
        for _ in 0..<5 { h.poll([Self.forkPR()]) }
        #expect(!h.dispatched)
        #expect(h.tracker.autoRebaseAttempted.isEmpty)
        #expect(h.stuckEvents.isEmpty)
        #expect(h.state.autoRebaseState[h.session.id] == nil)
    }

    @Test func aForkPRThatTurnsConflictingIsDispatchedWithoutRearming() {
        let h = Harness()
        h.poll([Self.forkPR()])
        #expect(!h.dispatched)

        // Same head, but GitHub now says the base conflicts: nothing was
        // latched while it was skipped, so this poll dispatches.
        h.poll([Self.forkPR(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY")])
        #expect(h.dispatched)
    }

    @Test func behindForkPRIsDispatched() {
        let h = Harness()
        h.poll([Self.forkPR(mergeStateStatus: "BEHIND")])
        #expect(h.dispatched)
    }

    @Test func sameRepoBlockedPRIsStillDispatched() {
        // #944's widened filter is untouched for same-repo PRs.
        let h = Harness()
        h.poll([Self.forkPR(isCrossRepository: false)])
        #expect(h.dispatched)
    }

    @Test func skipBookkeepingIsDroppedWithTheHead() {
        let h = Harness()
        h.poll([Self.forkPR()])
        #expect(h.tracker.autoRebase.autoRebaseCrossRepoSkips.count == 1)
        h.poll([Self.forkPR(head: "beadcafe")])
        #expect(h.tracker.autoRebase.autoRebaseCrossRepoSkips.keys.allSatisfy { $0.hasSuffix("beadcafe") })
    }

    // MARK: - Record merging

    @Test func mergingRecordsKeepsTheForkFields() {
        let fork = Self.forkPR()
        let bare = PRRecord(number: 56607, url: Self.prURL, state: "OPEN")
        for merged in [IssueTracker.mergePRRecords(fork, bare), IssueTracker.mergePRRecords(bare, fork)] {
            #expect(merged.isCrossRepository)
            #expect(merged.headRepoNameWithOwner == "dgershman/litellm")
            #expect(merged.headRepoURL == "https://github.com/dgershman/litellm")
        }
        let relabeled = BoardPoller.withLabels(fork, labels: [LabelInfo(name: "x")])
        #expect(relabeled.isCrossRepository && relabeled.headRepoURL == fork.headRepoURL)
        let moved = BoardPoller.withURL(fork, url: "https://example.com/pull/1")
        #expect(moved.isCrossRepository && moved.headRepoNameWithOwner == fork.headRepoNameWithOwner)
    }
}
