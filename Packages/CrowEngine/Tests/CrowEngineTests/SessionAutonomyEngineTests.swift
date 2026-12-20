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

        init(isDraft: Bool = false, title: String = "Add the thing", labels: [String] = []) {
            _isDraft = isDraft
            _title = title
            _labels = labels
        }

        var calls: [[String]] { lock.withLock { recorded } }
        var isDraft: Bool { lock.withLock { _isDraft } }
        var title: String { lock.withLock { _title } }
        var labels: [String] { lock.withLock { _labels } }
        /// Calls that change the PR on GitHub.
        var writes: [[String]] { calls.filter { !($0.count > 2 && $0[1] == "api" && $0[2] == "graphql") } }

        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            lock.withLock {
                recorded.append(args)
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
            return """
            {"data":{"repository":{"squashMergeAllowed":true,"autoMergeAllowed":true,"nameWithOwner":"acme/tools",
              "pullRequest":{"number":42,"url":"\(SessionAutonomyEngineTests.prURL)","title":"\(_title)","state":"OPEN",
                "isDraft":\(_isDraft),"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"",
                "headRefName":"feature/x","headRefOid":"abc1234def5678","labels":{"nodes":[\(labels)]},
                "statusCheckRollup":{"state":"SUCCESS"},
                "latestReviews":{"nodes":[]},"reviewAuthors":{"nodes":[]},"reviewRequests":{"totalCount":0,"nodes":[]}}}}}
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

    static func pr(
        isDraft: Bool = false, labeled: Bool = true, reviewDecision: String = "",
        checksState: String = "SUCCESS", repoAutoMergeAllowed: Bool? = true
    ) -> PRRecord {
        PRRecord(
            number: 42, url: prURL, state: "OPEN", mergeable: "MERGEABLE",
            mergeStateStatus: isDraft ? "DRAFT" : "CLEAN", reviewDecision: reviewDecision, isDraft: isDraft,
            headRefName: "feature/x", headRefOid: "abc1234", baseRefName: "main", repoNameWithOwner: "acme/tools",
            labels: labeled ? [LabelInfo(name: "crow:merge", color: "0E8A16")] : [],
            checksState: checksState, reviewsFetched: true, repoAutoMergeAllowed: repoAutoMergeAllowed)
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
            #expect(message.contains("crow set-autonomy --session \(h.session.id.uuidString) send"))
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

    @Test func theSameSessionWithTheFlagOffArmsAutoMergeAsBefore() {
        let h = Self.harness(flagOn: false, autonomy: .stop)
        let pr = Self.pr(reviewDecision: "APPROVED")
        let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr])
        #expect(outcome.dispatch == .enable)
    }

    @Test func aFullSendPRIsHeldUntilTheGatePasses() {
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
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved]).dispatch == .enable)
    }

    @Test func aFullSendPRInAMergeWithoutReviewRepoPassesUnreviewed() {
        let h = Self.harness(
            flagOn: true, autonomy: .send,
            workspaces: [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"])])
        let pr = Self.pr(reviewDecision: "")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr]).dispatch == .enable)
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

    @Test func disarmingLeavesAutoMergeAloneWhenCrowNeverArmedIt() async {
        let h = Self.harness(flagOn: true, autonomy: .stop)
        _ = await h.tracker.disarmForFullStop(sessionID: h.session.id)
        #expect(!h.shell.calls.contains { $0.contains("--disable-auto") })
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

    @Test func theMergeGateNamesAFullStopSession() async throws {
        let h = Self.harness(flagOn: true, shell: ScriptedGitHub(labels: ["crow:merge"]))
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(report.verdict.reasons.first == .fullStop)
        #expect(report.json["autonomy_source"] == .string("no-ticket"))
    }

    // MARK: - Rules for Merge PR and the CI queue

    @Test func mergePRAndTheQueueFollowTheRepoListsOnlyWithTheFlagOn() {
        let lists = [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"], selfReviewRepos: ["acme/tools"])]
        let on = Self.harness(flagOn: true, workspaces: lists)
        #expect(on.tracker.mergeGateRules(sessionID: on.session.id, repoSlug: "acme/tools", approval: .board)
            == MergeGateRules(approval: .board, mergeWithoutReview: true, selfReview: true))
        let off = Self.harness(flagOn: false, workspaces: lists)
        #expect(off.tracker.mergeGateRules(sessionID: off.session.id, repoSlug: "acme/tools", approval: .board)
            == MergeGateRules(approval: .board))
        #expect(off.tracker.mergeGateRules(sessionID: off.session.id, repoSlug: "acme/tools", approval: .decision)
            == .approvedOnly)
    }

    // MARK: - Helpers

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
