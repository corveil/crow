import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1817: session merge modes, enforced by crowd, behind the
/// `session.autonomy` trial flag.
///
/// - `add-merge-label` refuses a full-stop session and names the mode.
/// - The watcher skips a full-stop session with its own skip reason, and holds
///   a full-send session's merge on the merge gate.
/// - crowd labels a full-send PR `crow:merge` when it leaves draft.
/// - `mark-wip` turns the PR into a draft titled `WIP: …`, once.
/// - With the flag off, none of it happens.
@Suite("Session merge modes in crowd (crow#1817)")
@MainActor
struct SessionAutonomyEngineTests {
    /// A `gh` that answers the merge snapshot from a mutable PR and records
    /// every call. The writes change the PR, so a second `mark-wip` reads them.
    final class ScriptedGitHub: ShellRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        private var _isDraft: Bool
        private var _title: String
        private var _labels: [String]
        private let checksState: String
        /// The states of the PR's latest reviews, one reviewer each.
        private let latestReviewStates: [String]
        /// A call whose args contain one of these fails, as gh would, with
        /// `failureOutput`.
        private let failing: Set<String>
        private let failureOutput: String
        /// The session whose `Crow-Session` trailer the PR's commit carries,
        /// so a merge attempt gets past the authorship check.
        private var _crowSession: UUID?

        init(
            isDraft: Bool = false, title: String = "Add the thing", labels: [String] = [],
            checksState: String = "SUCCESS", latestReviewStates: [String] = [], failing: Set<String> = [],
            failureOutput: String = "GraphQL: Something went wrong"
        ) {
            _isDraft = isDraft
            _title = title
            _labels = labels
            self.checksState = checksState
            self.latestReviewStates = latestReviewStates
            self.failing = failing
            self.failureOutput = failureOutput
        }

        var crowSession: UUID? {
            get { lock.withLock { _crowSession } }
            set { lock.withLock { _crowSession = newValue } }
        }

        var calls: [[String]] { lock.withLock { recorded } }
        var isDraft: Bool { lock.withLock { _isDraft } }
        var title: String { lock.withLock { _title } }
        var labels: [String] { lock.withLock { _labels } }
        /// Calls that change the PR on GitHub.
        var writes: [[String]] { calls.filter { !($0.count > 2 && $0[1] == "api" && $0[2] == "graphql") } }

        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            lock.withLock { recorded.append(args) }
            if args.contains(where: { failing.contains($0) }) {
                throw ShellRunnerError.nonZeroExit(exitCode: 1, output: failureOutput)
            }
            if args == ["gh", "api", "/repos/acme/tools/pulls/42/commits"] {
                let trailer = lock.withLock { _crowSession }.map { "\\n\\nCrow-Session: \($0.uuidString)" } ?? ""
                return #"[{"sha":"abc1234def5678","commit":{"message":"Add the thing\#(trailer)"}}]"#
            }
            lock.withLock {
                if args.count > 2, args[1] == "pr", args[2] == "ready", args.contains("--undo") { _isDraft = true }
                if args.count > 2, args[1] == "pr", args[2] == "edit" {
                    if let title = args.first(where: { $0.hasPrefix("--title=") }) {
                        _title = String(title.dropFirst("--title=".count))
                    }
                    if let i = args.firstIndex(of: "--add-label"), i + 1 < args.count { _labels.append(args[i + 1]) }
                    if let i = args.firstIndex(of: "--remove-label"), i + 1 < args.count {
                        _labels.removeAll { $0 == args[i + 1] }
                    }
                }
            }
            guard args.count > 2, args[1] == "api", args[2] == "graphql",
                  args.contains(where: { $0.contains("squashMergeAllowed") }) else { return "" }
            return lock.withLock { snapshotJSON() }
        }

        private func snapshotJSON() -> String {
            let labels = _labels.map { #"{"name":"\#($0)"}"# }.joined(separator: ",")
            let reviews = latestReviewStates.enumerated()
                .map {
                    #"{"state":"\#($0.element)","author":{"login":"reviewer\#($0.offset)"},"#
                        + #""commit":{"oid":"abc1234def5678"}}"#
                }
                .joined(separator: ",")
            return """
            {"data":{"repository":{"squashMergeAllowed":true,"autoMergeAllowed":true,"nameWithOwner":"acme/tools",
              "pullRequest":{"number":42,"url":"\(SessionAutonomyEngineTests.prURL)","title":"\(_title)","state":"OPEN",
                "isDraft":\(_isDraft),"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"",
                "headRefName":"feature/x","headRefOid":"abc1234def5678","labels":{"nodes":[\(labels)]},
                "statusCheckRollup":\(checksState.isEmpty ? "null" : #"{"state":"\#(checksState)"}"#),
                "latestReviews":{"nodes":[\(reviews)]},"reviewAuthors":{"nodes":[\(reviews)]},
                "reviewRequests":{"totalCount":0,"nodes":[]}}}}}
            """
        }
    }

    nonisolated static let prURL = "https://github.com/acme/tools/pull/42"
    nonisolated static let ticketURL = "https://github.com/acme/tools/issues/9"

    static func tempStore() -> JSONStore {
        JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1817-autonomy-\(UUID().uuidString)"))
    }

    static func config(flagOn: Bool, workspaces: [WorkspaceInfo] = []) -> AppConfig {
        var config = AppConfig(workspaces: workspaces)
        if flagOn { try? ExperimentFlags.startTrial(.sessionAutonomy, now: Date(), in: &config) }
        return config
    }

    struct Harness {
        let tracker: IssueTracker
        let state: AppState
        let session: Session
        let shell: ScriptedGitHub
    }

    /// A work session with a linked PR, ticketless unless `ticket`.
    static func harness(
        flagOn: Bool, autonomy: SessionAutonomy? = nil, ticket: Bool = false,
        workspaces: [WorkspaceInfo] = [], shell: ScriptedGitHub = ScriptedGitHub(),
        autoMergeEnabledAt: Date? = nil
    ) -> Harness {
        let state = AppState()
        let session = Session(
            name: "feature/x", kind: .work, ticketURL: ticket ? ticketURL : nil, provider: .github,
            autoMergeEnabledAt: autoMergeEnabledAt, autonomy: autonomy)
        state.sessions = [session]
        state.links[session.id] = [SessionLink(sessionID: session.id, label: "PR #42", url: prURL, linkType: .pr)]
        state.prStatus[session.id] = PRStatus()
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(shellRunner: shell), store: tempStore())
        let config = Self.config(flagOn: flagOn, workspaces: workspaces)
        tracker.mergeWithoutReviewConfigProvider = { config }
        tracker.autoMergeWatcherEnabledProvider = { true }
        return Harness(tracker: tracker, state: state, session: session, shell: shell)
    }

    /// A PR at head `abc1234`. An approving review, if any, was given on
    /// `approvedOn` (the head unless a test says otherwise).
    static func pr(
        isDraft: Bool = false, labeled: Bool = true, reviewDecision: String = "",
        checksState: String = "SUCCESS", repoAutoMergeAllowed: Bool? = true, latestReviewStates: [String] = [],
        head: String = "abc1234", approvedOn: String? = nil, pendingReviewers: [String] = [],
        changesRequestedBy: [String] = []
    ) -> PRRecord {
        let approved = reviewDecision == "APPROVED" || latestReviewStates.contains("APPROVED")
        return PRRecord(
            number: 42, url: prURL, state: "OPEN", mergeable: "MERGEABLE",
            mergeStateStatus: isDraft ? "DRAFT" : "CLEAN", reviewDecision: reviewDecision, isDraft: isDraft,
            headRefName: "feature/x", headRefOid: head, baseRefName: "main", repoNameWithOwner: "acme/tools",
            labels: labeled ? [LabelInfo(name: "crow:merge", color: "0E8A16")] : [],
            checksState: checksState, latestReviewStates: latestReviewStates,
            approvedCommitOids: approved ? [approvedOn ?? head] : [],
            changesRequestedReviewerLogins: changesRequestedBy, pendingReviewerLogins: pendingReviewers,
            hasPendingReviewRequest: !pendingReviewers.isEmpty, reviewsFetched: true,
            repoAutoMergeAllowed: repoAutoMergeAllowed)
    }

    // MARK: - add-merge-label

    @Test func addMergeLabelRefusesAFullStopSessionAndNamesTheMode() async {
        let h = Self.harness(flagOn: true)  // ticketless: full-stop by default
        do {
            _ = try await h.tracker.addMergeLabel(sessionID: h.session.id)
            Issue.record("add-merge-label went through on a full-stop session")
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            #expect(message.contains("full-stop"))
            #expect(message.contains("Merge PR"))
            // The caller is usually the session's own agent: no way out named.
            #expect(!message.contains("set-autonomy"))
            #expect(!message.contains("send"))
        }
        #expect(h.shell.writes.isEmpty, "nothing reached GitHub")
    }

    @Test func addMergeLabelWorksWithTheFlagOff() async throws {
        let h = Self.harness(flagOn: false)
        _ = try await h.tracker.addMergeLabel(sessionID: h.session.id)
        #expect(h.shell.calls.contains { $0.contains("--add-label") && $0.contains("crow:merge") })
    }

    @Test func aTicketedSessionWithNoModeKeepsTheLabelRule() async throws {
        let h = Self.harness(flagOn: true, ticket: true)
        #expect(h.tracker.autonomy(for: h.session) == nil)
        _ = try await h.tracker.addMergeLabel(sessionID: h.session.id)
        #expect(h.shell.calls.contains { $0.contains("--add-label") })
    }

    @Test func aFullSendSessionMayStillBeLabeled() async throws {
        let h = Self.harness(flagOn: true, autonomy: .send)
        _ = try await h.tracker.addMergeLabel(sessionID: h.session.id)
        #expect(h.shell.calls.contains { $0.contains("--add-label") })
    }

    // MARK: - The watcher

    @Test func theWatcherSkipsAFullStopSessionAndSaysWhy() {
        let h = Self.harness(flagOn: true, autonomy: .stop, ticket: true)
        let pr = Self.pr(reviewDecision: "APPROVED")
        let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr])
        #expect(outcome.dispatch == .none)
        #expect(outcome.skip == "#42:full-stop")
        #expect(h.state.autoMergeState[h.session.id]?.reason == "full-stop")
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("full-stop") == true)
        #expect(!h.tracker.autoMergeInFlight.contains(pr.url))
    }

    @Test func anUnlabeledFullStopPRShowsNoVerdict() {
        let h = Self.harness(flagOn: true)
        let pr = Self.pr(labeled: false)
        let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr])
        #expect(outcome.skip == "#42:full-stop")
        #expect(h.state.autoMergeState[h.session.id] == nil)
    }

    @Test func theSameSessionWithTheFlagOffArmsAutoMergeAsBefore() async throws {
        let h = Self.harness(flagOn: false, autonomy: .stop)
        let pr = Self.pr(reviewDecision: "APPROVED")
        let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr])
        #expect(outcome.dispatch == .enable)
        try await Self.drain(h)
    }

    @Test func aFullSendPRIsHeldUntilTheGatePasses() async throws {
        // GitHub allows auto-merge, so the watcher would arm `--auto` on any
        // labeled PR; full-send holds it on the whole gate first.
        let h = Self.harness(flagOn: true, autonomy: .send)
        let unreviewed = Self.pr(reviewDecision: "")
        let held = h.tracker.evaluateAutoMerge(session: h.session, byURL: [unreviewed.url: unreviewed])
        #expect(held.dispatch == .none)
        #expect(held.skip == "#42:merge-gate-hold(not-approved)")
        #expect(h.state.autoMergeState[h.session.id]?.reason == "merge-gate-hold")
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("isn't approved") == true)
        #expect(!h.tracker.autoMergeInFlight.contains(unreviewed.url))

        let pending = Self.pr(reviewDecision: "APPROVED", checksState: "PENDING")
        let stillHeld = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pending.url: pending])
        #expect(stillHeld.skip == "#42:merge-gate-hold(checks-not-passing)")

        let approved = Self.pr(reviewDecision: "APPROVED")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
            .dispatch == .directMerge)
        try await Self.drain(h)
    }

    @Test func aFullSendPRInAMergeWithoutReviewRepoPassesUnreviewed() async throws {
        let h = Self.harness(
            flagOn: true, autonomy: .send,
            workspaces: [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"])])
        let pr = Self.pr(reviewDecision: "")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr]).dispatch == .directMerge)
        // An approval of an earlier commit leaves it no worse off than none.
        let stale = Self.pr(reviewDecision: "", latestReviewStates: ["APPROVED"], approvedOn: "0ld0ld0")
        let h2 = Self.harness(
            flagOn: true, autonomy: .send,
            workspaces: [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"])])
        #expect(h2.tracker.evaluateAutoMerge(session: h2.session, byURL: [stale.url: stale]).dispatch == .directMerge)
        try await Self.drain(h)
        try await Self.drain(h2)
    }

    /// GitHub leaves the review decision empty when branch protection
    /// requires no review, even after an approving review (crow#1817 review).
    /// The hold counts the latest approving review, as Merge PR does.
    @Test func aFullSendPRApprovedInARepoThatRequiresNoReviewMerges() async throws {
        let h = Self.harness(flagOn: true, autonomy: .send)
        let approved = Self.pr(reviewDecision: "", latestReviewStates: ["APPROVED"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
            .dispatch == .directMerge)
        // A later change request still holds it.
        let h2 = Self.harness(flagOn: true, autonomy: .send)
        let objected = Self.pr(reviewDecision: "", latestReviewStates: ["APPROVED", "CHANGES_REQUESTED"])
        let held = h2.tracker.evaluateAutoMerge(session: h2.session, byURL: [objected.url: objected])
        #expect(held.skip == "#42:merge-gate-hold(changes-requested)")
        try await Self.drain(h)
    }

    /// The same PR in a repo that forbids GitHub's auto-merge takes the
    /// direct merge, on the same approval rule as the hold (crow#1817 review
    /// round 2). A session whose label decides keeps `reviewDecision`.
    @Test func anApprovedFullSendPRInARepoWithoutAutoMergeMergesDirectly() async throws {
        let approved = Self.pr(reviewDecision: "", repoAutoMergeAllowed: false, latestReviewStates: ["APPROVED"])
        let h = Self.harness(flagOn: true, autonomy: .send)
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved]).dispatch == .directMerge)
        // Approved, so not "green but unreviewed": no opt-in hint.
        #expect(!AutoMergeController.isGreenButUnreviewed(
            pr: approved, session: h.session, mergeWithoutReview: false, approval: .unattended))

        let ticketed = Self.harness(flagOn: true, ticket: true)
        let outcome = ticketed.tracker.evaluateAutoMerge(session: ticketed.session, byURL: [approved.url: approved])
        #expect(outcome.dispatch == .none)
        #expect(outcome.skip == "#42:\(AutoMergeController.AutoMergeSkipReason.repoDisallowsAutoMergePending.rawValue)")
        try await Self.drain(h)
    }

    @Test func aGreenUnreviewedFullSendPRNamesTheOptIn() {
        let h = Self.harness(flagOn: true, autonomy: .send, workspaces: [WorkspaceInfo(name: "Acme")])
        let unreviewed = Self.pr(reviewDecision: "")
        _ = h.tracker.evaluateAutoMerge(session: h.session, byURL: [unreviewed.url: unreviewed])
        let message = h.state.autoMergeState[h.session.id]?.message ?? ""
        #expect(message.contains("--merge-without-review-repo acme/tools"))
        // Anything else holding it: no opt-in, it wouldn't merge anyway.
        let h2 = Self.harness(flagOn: true, autonomy: .send)
        let pending = Self.pr(reviewDecision: "", checksState: "PENDING")
        _ = h2.tracker.evaluateAutoMerge(session: h2.session, byURL: [pending.url: pending])
        #expect(h2.state.autoMergeState[h2.session.id]?.message.contains("merge-without-review") == false)
    }

    /// gh merges a mergeable PR at once instead of arming auto-merge: say it
    /// merges now.
    @Test func theEnabledMessageSaysWhenGitHubMergesAtOnce() {
        typealias C = AutoMergeController
        for status in ["CLEAN", "HAS_HOOKS", "UNSTABLE"] {
            #expect(C.enabledMessage(mergeStateStatus: status).contains("merges it now"))
        }
        for status in ["BLOCKED", "BEHIND", "UNKNOWN"] {
            #expect(C.enabledMessage(mergeStateStatus: status).hasPrefix("Auto-merge is enabled."))
        }
    }

    // MARK: - The unattended approval and the pinned merge (review round 4)

    /// An approval of an earlier commit doesn't cover the head: a repo that
    /// requires no review, or doesn't dismiss stale approvals, keeps it
    /// through later pushes, and those commits are unreviewed.
    @Test(arguments: ["", "APPROVED"])
    func aFullSendPRApprovedOnAnEarlierCommitIsHeld(reviewDecision: String) {
        let h = Self.harness(flagOn: true, autonomy: .send)
        let pushedSince = Self.pr(
            reviewDecision: reviewDecision, latestReviewStates: ["APPROVED"], head: "def5678", approvedOn: "abc1234")
        let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pushedSince.url: pushedSince])
        #expect(outcome.dispatch == .none)
        #expect(outcome.skip == "#42:merge-gate-hold(approval-stale)")
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("earlier commit") == true)
        #expect(!h.tracker.autoMergeInFlight.contains(pushedSince.url))
    }

    /// GitHub drops a change request from `latestReviews` once its author is
    /// re-requested, so a pending request holds an unattended merge even
    /// beside another reviewer's approval.
    @Test func aFullSendPRWaitsForAReRequestedReviewer() {
        let h = Self.harness(flagOn: true, autonomy: .send)
        let reRequested = Self.pr(latestReviewStates: ["APPROVED"], pendingReviewers: ["alice"])
        let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [reRequested.url: reRequested])
        #expect(outcome.skip == "#42:merge-gate-hold(review-request-pending)")
        let visible = Self.pr(
            latestReviewStates: ["APPROVED"], pendingReviewers: ["alice"], changesRequestedBy: ["alice"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [visible.url: visible]).skip
            == "#42:merge-gate-hold(review-request-pending)")
    }

    /// Full-send merges the head the gate checked, with
    /// `--match-head-commit`, and never arms GitHub auto-merge. A session
    /// whose label decides still arms `--auto`, unpinned, as before.
    @Test func aFullSendMergeIsPinnedToTheHeadTheGateChecked() async throws {
        let h = Self.harness(flagOn: true, autonomy: .send)
        h.shell.crowSession = h.session.id
        let approved = Self.pr(latestReviewStates: ["APPROVED"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
            .dispatch == .directMerge)
        try await Self.drain(h)
        let merges = h.shell.calls.filter { $0.starts(with: ["gh", "pr", "merge"]) }
        #expect(merges == [["gh", "pr", "merge", Self.prURL, "--squash", "--delete-branch",
                            "--match-head-commit", "abc1234"]])
        #expect(h.state.sessions.first?.autoMergeEnabledAt != nil)
        #expect(h.state.autoMergeState[h.session.id]?.phase == .merged)
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("full-send") == true)

        let labelRule = Self.harness(flagOn: true, ticket: true)
        labelRule.shell.crowSession = labelRule.session.id
        let decided = Self.pr(reviewDecision: "APPROVED")
        #expect(labelRule.tracker.evaluateAutoMerge(session: labelRule.session, byURL: [decided.url: decided])
            .dispatch == .enable)
        try await Self.drain(labelRule)
        let armed = labelRule.shell.calls.filter { $0.starts(with: ["gh", "pr", "merge"]) }
        #expect(armed.count == 1)
        #expect(armed.first?.contains("--auto") == true)
        #expect(armed.first?.contains("--match-head-commit") == false)
    }

    /// A pinned merge refused because the head moved, or because GitHub no
    /// longer reports the PR mergeable, merged nothing: it isn't latched, and
    /// the next poll runs the gate on what GitHub reports then. Any other
    /// failure latches, as every direct merge does.
    @Test(arguments: [
        ("GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)", true),
        ("X Pull request acme/tools#42 is not mergeable: the base branch policy prohibits the merge.", true),
        ("GraphQL: Resource not accessible by integration (mergePullRequest)", false),
    ])
    func aRefusedFullSendMergeIsCheckedAgainOnlyWhenNothingMerged(output: String, retried: Bool) async throws {
        let h = Self.harness(
            flagOn: true, autonomy: .send,
            shell: ScriptedGitHub(failing: ["--match-head-commit"], failureOutput: output))
        h.shell.crowSession = h.session.id
        let approved = Self.pr(latestReviewStates: ["APPROVED"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
            .dispatch == .directMerge)
        try await Self.drain(h)
        #expect(h.state.sessions.first?.autoMergeEnabledAt == nil, "nothing merged")
        #expect(h.tracker.autoMergeInFlight.contains(Self.prURL) == !retried)
        #expect(h.tracker.autoMerge.autoMergePermanentSkips[Self.prURL]
            == (retried ? nil : AutoMergeController.AutoMergeSkipReason.directMergeFailed.rawValue))
        guard retried else { return }
        // The next poll sees the pushed head: the approval no longer covers it.
        let moved = Self.pr(latestReviewStates: ["APPROVED"], head: "def5678", approvedOn: "abc1234")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [moved.url: moved]).skip
            == "#42:merge-gate-hold(approval-stale)")
    }

    // MARK: - Full-send labeling

    @Test func theLabelGoesOnOncePerReadyPhase() {
        typealias C = AutoMergeController
        let draft = Self.pr(isDraft: true, labeled: false)
        let ready = Self.pr(labeled: false)
        let labeled = Self.pr(labeled: true)
        #expect(C.fullSendLabelAction(pr: draft, alreadyHandled: false, failures: 0) == .forget)
        #expect(C.fullSendLabelAction(pr: draft, alreadyHandled: true, failures: 0) == .forget)
        #expect(C.fullSendLabelAction(pr: ready, alreadyHandled: false, failures: 0) == .add)
        // A person took the label off: crowd leaves it off until the next draft.
        #expect(C.fullSendLabelAction(pr: ready, alreadyHandled: true, failures: 0) == .none)
        #expect(C.fullSendLabelAction(pr: labeled, alreadyHandled: false, failures: 0) == .remember)
        #expect(C.fullSendLabelAction(pr: labeled, alreadyHandled: true, failures: 0) == .none)
        #expect(C.fullSendLabelAction(pr: ready, alreadyHandled: false, failures: C.maxFullSendLabelFailures) == .none)
    }

    @Test func aFullSendPRGetsTheLabelWhenItLeavesDraft() async throws {
        let h = Self.harness(flagOn: true, autonomy: .send)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(isDraft: true, labeled: false)])
        await Self.settle()
        #expect(!h.shell.calls.contains { $0.contains("--add-label") }, "a draft isn't labeled")

        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        try await Self.waitFor { h.shell.calls.contains { $0.contains("--add-label") && $0.contains("crow:merge") } }

        // The next poll doesn't add it again.
        let adds = h.shell.calls.filter { $0.contains("--add-label") }.count
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        await Self.settle()
        #expect(h.shell.calls.filter { $0.contains("--add-label") }.count == adds)
    }

    @Test func noLabelWithTheFlagOffOrForAFullStopSession() async {
        for h in [Self.harness(flagOn: false, autonomy: .send), Self.harness(flagOn: true, autonomy: .stop)] {
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
            await Self.settle()
            #expect(!h.shell.calls.contains { $0.contains("--add-label") })
        }
    }

    // MARK: - mark-wip

    @Test func markWIPMakesADraftAndPrefixesTheTitleOnce() async throws {
        let h = Self.harness(flagOn: true)
        let first = try await h.tracker.markWIP(sessionID: h.session.id)
        #expect(first.madeDraft && first.retitled)
        #expect(first.title == "WIP: Add the thing")
        #expect(h.shell.isDraft)
        #expect(h.shell.title == "WIP: Add the thing")
        let writes = h.shell.writes.count

        let second = try await h.tracker.markWIP(sessionID: h.session.id)
        #expect(!second.madeDraft && !second.retitled)
        #expect(second.json["changed"] == .bool(false))
        #expect(h.shell.writes.count == writes, "the second run changes nothing more")
        #expect(h.shell.title == "WIP: Add the thing")
    }

    @Test func markWIPLeavesAWIPTitleAlone() async throws {
        let h = Self.harness(flagOn: true, shell: ScriptedGitHub(title: "wip: half done"))
        let result = try await h.tracker.markWIP(sessionID: h.session.id)
        #expect(result.madeDraft && !result.retitled)
        #expect(h.shell.title == "wip: half done")
    }

    @Test func markWIPNeedsTheFlag() async {
        let h = Self.harness(flagOn: false)
        await #expect(throws: SessionActionError.self) { try await h.tracker.markWIP(sessionID: h.session.id) }
        #expect(h.shell.calls.isEmpty)
    }

    // MARK: - Turning full-stop

    @Test func turningFullStopTakesThePROffEveryMergePath() async {
        let h = Self.harness(
            flagOn: true, autonomy: .stop, shell: ScriptedGitHub(labels: ["crow:merge"]), autoMergeEnabledAt: Date())
        h.state.prStatus[h.session.id]?.hasMergeLabel = true
        let warnings = await h.tracker.disarmForFullStop(sessionID: h.session.id)
        #expect(warnings.isEmpty)
        #expect(h.shell.calls.contains { $0.contains("--remove-label") && $0.contains("crow:merge") })
        #expect(h.shell.calls.contains { $0.contains("--disable-auto") })
        #expect(h.state.prStatus[h.session.id]?.hasMergeLabel == false)
        #expect(h.state.sessions.first?.autoMergeEnabledAt == nil)
    }

    /// A provider that can't change labels or auto-merge disarms nothing, and
    /// says so instead of reporting a clean disarm (crow#1817 review round 3).
    @Test func aDisarmTheProviderCantDoIsAWarning() async {
        let h = Self.harness(flagOn: true, autonomy: .stop, autoMergeEnabledAt: Date())
        h.state.sessions[0].provider = .gitlab
        let warnings = await h.tracker.disarmForFullStop(sessionID: h.session.id)
        #expect(warnings.count == 1)
        #expect(warnings.first?.contains("check the PR by hand") == true)
        #expect(h.shell.writes.isEmpty)
        #expect(h.state.sessions.first?.autoMergeEnabledAt != nil, "nothing claims it was turned off")
    }

    @Test func disarmingLeavesAutoMergeAloneWhenCrowNeverArmedIt() async {
        let h = Self.harness(flagOn: true, autonomy: .stop)
        _ = await h.tracker.disarmForFullStop(sessionID: h.session.id)
        #expect(!h.shell.calls.contains { $0.contains("--disable-auto") })
    }

    /// crow#1817 review: a session turns full-stop without `set-autonomy`
    /// when the flag is turned on over a ticketless session labeled and armed
    /// while it was off. The watcher disarms it on its next pass, with the
    /// watcher on or off, and only once.
    @Test(arguments: [true, false])
    func theFlagTurnedOnOverAnArmedSessionDisarmsItOnTheNextPass(watcherOn: Bool) async throws {
        let h = Self.harness(
            flagOn: true, shell: ScriptedGitHub(labels: ["crow:merge"]), autoMergeEnabledAt: Date())
        h.tracker.autoMergeWatcherEnabledProvider = { watcherOn }
        #expect(h.tracker.autonomy(for: h.session)?.mode == .stop)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: true)])
        try await Self.waitFor { h.state.sessions.first?.autoMergeEnabledAt == nil }
        #expect(h.shell.calls.contains { $0.contains("--remove-label") && $0.contains("crow:merge") })
        #expect(h.shell.calls.contains { $0.contains("--disable-auto") })
        #expect(!h.shell.calls.contains { $0.contains("--auto") }, "nothing armed it again")

        // Disarmed: the next pass finds nothing to do.
        try await Self.waitFor { h.tracker.autoMerge.fullStopDisarming.isEmpty }
        let writes = h.shell.writes.count
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        await Self.settle()
        #expect(h.shell.writes.count == writes)
    }

    @Test func aFailingDisarmIsRetriedUpToTheCap() async throws {
        let h = Self.harness(
            flagOn: true, shell: ScriptedGitHub(labels: ["crow:merge"], failing: ["--disable-auto"]),
            autoMergeEnabledAt: Date())
        let cap = AutoMergeController.maxFullStopDisarmFailures
        for attempt in 1...cap + 2 {
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
            try await Self.waitFor { h.tracker.autoMerge.fullStopDisarming.isEmpty }
            let tries = h.shell.calls.filter { $0.contains("--disable-auto") }.count
            #expect(tries == min(attempt, cap))
        }
        #expect(h.state.sessions.first?.autoMergeEnabledAt != nil, "still armed: nothing claimed otherwise")
        // A mode change clears the count.
        h.state.sessions[0].autonomy = .send
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        await Self.settle()
        #expect(h.tracker.autoMerge.fullStopDisarmFailures[Self.prURL] == nil)
    }

    @Test func anUnlabeledUnarmedFullStopPRIsLeftAlone() async {
        let h = Self.harness(flagOn: true)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        await Self.settle()
        #expect(h.shell.calls.isEmpty)
    }

    /// Send, then stop, then send again: the stop takes the label off, so the
    /// second full-send phase labels the PR again (crow#1817 review).
    @Test func goingBackToFullSendLabelsThePRAgain() async throws {
        let h = Self.harness(flagOn: true, autonomy: .send)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        try await Self.waitFor { h.shell.calls.filter { $0.contains("--add-label") }.count == 1 }

        h.state.sessions[0].autonomy = .stop
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: true)])
        try await Self.waitFor { h.shell.calls.contains { $0.contains("--remove-label") } }
        try await Self.waitFor { h.tracker.autoMerge.fullStopDisarming.isEmpty }

        h.state.sessions[0].autonomy = .send
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        try await Self.waitFor { h.shell.calls.filter { $0.contains("--add-label") }.count == 2 }
    }

    // MARK: - crow merge-gate

    @Test func theMergeGateReportsAndWritesNothing() async throws {
        let h = Self.harness(flagOn: true, autonomy: .send, shell: ScriptedGitHub(labels: ["crow:merge"]))
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(!report.verdict.pass)
        #expect(report.verdict.reasons == [.notApproved])
        #expect(report.json["pass"] == .bool(false))
        #expect(report.json["codes"] == .array([.string("not-approved")]))
        #expect(report.json["autonomy"] == .string("send"))
        #expect(report.json["session_id"] == .string(h.session.id.uuidString))
        #expect(h.shell.writes.isEmpty)
    }

    /// The report's review half is the unfiltered one crowd's CI queue reads
    /// (crow#1817 review): `no-checks-ran` stays in it beside the top-level
    /// `checks-not-passing`, so `queue.sh` and crowd agree.
    @Test func theMergeGateReviewHalfMatchesTheQueueWhenNoCheckRan() async throws {
        let h = Self.harness(
            flagOn: true, autonomy: .send,
            workspaces: [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"])],
            shell: ScriptedGitHub(labels: ["crow:merge"], checksState: ""))
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(report.verdict.reasons.contains(.checksNotPassing))
        #expect(!report.verdict.reasons.contains(.noChecksRan), "said once at the top")
        let review = report.json["review"]?.objectValue
        #expect(review?["pass"] == .bool(false))
        #expect(review?["reasons"] == .array([.string(MergeGateReason.noChecksRan.sentence(report.facts))]))
        #expect(MergeGate.reviewReasons(report.facts, rules: report.rules) == [.noChecksRan])
    }

    /// `crow merge-gate` gives the watcher's answer for a full-send PR that
    /// GitHub left with an empty review decision after an approving review
    /// (crow#1817 review round 2): the seed and the cascade point the agent at
    /// the verb, and `queue.sh` reads its review half.
    @Test func theMergeGateCountsAFullSendSessionsApprovalAsTheWatcherDoes() async throws {
        let shell = ScriptedGitHub(labels: ["crow:merge"], latestReviewStates: ["APPROVED"])
        let h = Self.harness(flagOn: true, autonomy: .send, shell: shell)
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(report.verdict.pass)
        #expect(report.rules.approval == .unattended)
        let review = report.json["review"]?.objectValue
        #expect(review?["pass"] == .bool(true))
        #expect(review?["approval"] == .string("unattended"))
        let watched = Self.pr(reviewDecision: "", latestReviewStates: ["APPROVED"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [watched.url: watched])
            .dispatch == .directMerge)
        try await Self.drain(h)

        // A session whose label decides keeps GitHub's review decision.
        let ticketed = Self.harness(
            flagOn: true, ticket: true,
            shell: ScriptedGitHub(labels: ["crow:merge"], latestReviewStates: ["APPROVED"]))
        let other = try await ticketed.tracker.mergeGate(prURL: Self.prURL)
        #expect(other.verdict.reasons == [.notApproved])
        #expect(other.json["review"]?.objectValue?["approval"] == .string("decision"))
    }

    @Test func theMergeGateNamesAFullStopSession() async throws {
        let h = Self.harness(flagOn: true, shell: ScriptedGitHub(labels: ["crow:merge"]))
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(report.verdict.reasons.first == .fullStop)
        #expect(report.json["autonomy_source"] == .string("no-ticket"))
    }

    // MARK: - Rules for Merge PR and the CI queue

    @Test func theQueueAlwaysFollowsTheRepoListsAndMergePROnlyWithTheFlagOn() {
        let lists = [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"], selfReviewRepos: ["acme/tools"])]
        let on = Self.harness(flagOn: true, workspaces: lists)
        #expect(on.tracker.mergeGateRules(sessionID: on.session.id, repoSlug: "acme/tools", approval: .board)
            == MergeGateRules(approval: .board, mergeWithoutReview: true, selfReview: true))
        let off = Self.harness(flagOn: false, workspaces: lists)
        #expect(off.tracker.mergeGateRules(sessionID: off.session.id, repoSlug: "acme/tools", approval: .board)
            == MergeGateRules(approval: .board))
        #expect(off.tracker.mergeGateRules(sessionID: off.session.id, repoSlug: "acme/tools", approval: .decision)
            == MergeGateRules(approval: .decision, mergeWithoutReview: true, selfReview: true))
        #expect(off.tracker.mergeGateRules(sessionID: off.session.id, repoSlug: "acme/other", approval: .decision)
            == .approvedOnly)
    }

    /// `crow merge-gate` and the queue apply one review rule with the flag
    /// off (crow#1909), a stored full-send mode included.
    @Test func theMergeGateVerbReportsTheQueuesRuleWithTheFlagOff() async throws {
        let listed = [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"], selfReviewRepos: ["acme/tools"])]
        for (workspaces, rule) in [(listed, "merge-without-review+self-review"), ([], "approved")] {
            let h = Self.harness(
                flagOn: false, autonomy: .send, workspaces: workspaces,
                shell: ScriptedGitHub(labels: ["crow:merge"]))
            let report = try await h.tracker.mergeGate(prURL: Self.prURL)
            #expect(report.rules
                == h.tracker.mergeGateRules(sessionID: h.session.id, repoSlug: "acme/tools", approval: .decision))
            #expect(report.json["review"]?.objectValue?["rule"] == .string(rule))
            #expect(report.json["review"]?.objectValue?["approval"] == .string("decision"))
        }
    }

    /// The CI queue asks with `.decision` and Merge PR with `.board`. A
    /// full-send session's PR gets `.unattended` from the queue, the rule its
    /// merge is held on, and Merge PR keeps `.board`, since a person presses
    /// it (crow#1817 review rounds 2 and 4).
    @Test func theQueueCountsAFullSendSessionsApprovalAsTheWatcherDoes() {
        let send = Self.harness(flagOn: true, autonomy: .send)
        #expect(send.tracker.mergeGateRules(sessionID: send.session.id, repoSlug: "acme/tools", approval: .decision)
            == MergeGateRules(approval: .unattended))
        #expect(send.tracker.mergeGateRules(sessionID: send.session.id, repoSlug: "acme/tools", approval: .board)
            == MergeGateRules(approval: .board))
        let stop = Self.harness(flagOn: true, autonomy: .stop)
        #expect(stop.tracker.mergeGateRules(sessionID: stop.session.id, repoSlug: "acme/tools", approval: .decision)
            == .approvedOnly)
        let ticketed = Self.harness(flagOn: true, ticket: true)
        #expect(ticketed.tracker.mergeGateRules(
            sessionID: ticketed.session.id, repoSlug: "acme/tools", approval: .decision) == .approvedOnly)
        #expect(MergeGateApproval.forMode(nil, otherwise: .decision) == .decision)
        #expect(MergeGateApproval.forMode(.stop, otherwise: .board) == .board)
        #expect(MergeGateApproval.forMode(.send, otherwise: .decision) == .unattended)
        #expect(MergeGateApproval.forMode(.send, otherwise: .board) == .board)
    }

    // MARK: - Helpers

    /// Wait out the merge attempts a test dispatched. An attempt reads its
    /// tracker after it suspends, so it must not outlive the harness.
    static func drain(_ h: Harness) async throws {
        try await waitFor { h.tracker.autoMerge.attemptsRunning.isEmpty }
    }

    static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    static func waitFor(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("timed out")
    }
}
