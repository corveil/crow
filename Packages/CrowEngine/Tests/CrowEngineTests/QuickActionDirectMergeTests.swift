import Foundation
import Testing
import CrowCore
import CrowProvider
@testable import CrowEngine

/// CROW-1598: **Merge PR** on a GitHub session merges through the daemon via
/// the code backend instead of typing a prompt into the agent. No tmux and no
/// `gh`: the shell runner is a fake that answers the snapshot query and
/// records the merge argv.
@Suite("Quick action: direct Merge PR (CROW-1598)")
@MainActor
struct QuickActionDirectMergeTests {

    final class Host: ShellRunner, @unchecked Sendable {
        var snapshot: [String: Any] = Host.green()
        var allowed: (squash: Bool, merge: Bool, rebase: Bool) = (true, true, true)
        var mergeError: Error?
        var updateError: Error?
        var snapshotError: Error?
        var calls: [[String]] = []

        static let head = "abc1234def5678abc1234def5678abc1234def56"

        static func green() -> [String: Any] {
            [
                "number": 7, "url": "https://github.com/acme/app/pull/7", "state": "OPEN", "isDraft": false,
                "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": "APPROVED",
                "headRefName": "feature/x", "headRefOid": head,
                "statusCheckRollup": ["state": "SUCCESS"],
            ]
        }

        var merges: [[String]] { calls.filter { $0.starts(with: ["gh", "pr", "merge"]) } }
        var updates: [[String]] { calls.filter { $0.starts(with: ["gh", "pr", "update-branch"]) } }

        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            calls.append(args)
            if args.starts(with: ["gh", "api", "graphql"]) {
                if let snapshotError { throw snapshotError }
                let body: [String: Any] = ["data": ["repository": [
                    "squashMergeAllowed": allowed.squash,
                    "mergeCommitAllowed": allowed.merge,
                    "rebaseMergeAllowed": allowed.rebase,
                    "pullRequest": snapshot,
                ]]]
                return String(data: try JSONSerialization.data(withJSONObject: body), encoding: .utf8)!
            }
            if args.starts(with: ["gh", "pr", "merge"]), let mergeError { throw mergeError }
            if args.starts(with: ["gh", "pr", "update-branch"]), let updateError { throw updateError }
            return ""
        }
    }

    final class Pane: @unchecked Sendable {
        var command: String? = "claude"
        var delivered: [String] = []
    }

    struct Fixture {
        let appState: AppState
        let session: Session
        let host: Host
        let pane: Pane
        let coordinator: AutoRespondCoordinator
    }

    /// One field of the fresh snapshot set to a failing value.
    struct GateCase: Sendable, CustomTestStringConvertible {
        enum Value: Sendable { case string(String), bool(Bool), rollup(String?) }
        let field: String
        let value: Value
        let expected: ManualMergeGate

        var json: Any {
            switch value {
            case .string(let s): return s
            case .bool(let b): return b
            case .rollup(let state): return state.map { ["state": $0] as Any } ?? NSNull()
            }
        }
        var testDescription: String { "\(field)=\(value) → \(expected.rawValue)" }
    }

    static let prURL = "https://github.com/acme/app/pull/7"

    func fixture(provider: Provider? = nil, terminal: Bool = true, prLink: Bool = true) -> Fixture {
        let appState = AppState()
        let session = Session(name: "work", kind: .work, agentKind: .claudeCode, provider: provider)
        appState.sessions = [session]
        if prLink {
            appState.links[session.id] = [SessionLink(
                sessionID: session.id, label: "PR #7", url: Self.prURL, linkType: .pr)]
        }
        if terminal {
            let t = SessionTerminal(sessionID: session.id, name: "Claude", cwd: "/work", isManaged: true)
            appState.terminals[session.id] = [t]
            appState.terminalReadiness[t.id] = .agentLaunched
        }
        let host = Host()
        let pane = Pane()
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(shellRunner: host),
            settingsProvider: { AutoRespondSettings() },
            delivery: .init(
                canSend: { _ in true },
                deliver: { _, text in pane.delivered.append(text) },
                paneCommand: { _ in pane.command }))
        return Fixture(appState: appState, session: session, host: host, pane: pane, coordinator: coordinator)
    }

    // MARK: - Merging

    @Test("Merges with no managed terminal, pinned to the head, squash, branch deleted, no --admin")
    func mergesWithNoTerminal() async {
        let f = fixture(terminal: false)
        #expect(f.coordinator.supportsDirectMerge(sessionID: f.session.id))
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Host.head)
        #expect(result == .merged(prNumber: 7, method: .squash, agentNotified: false))
        #expect(f.host.merges == [[
            "gh", "pr", "merge", Self.prURL, "--squash", "--delete-branch", "--match-head-commit", Host.head,
        ]])
        #expect(f.coordinator.held[f.session.id] == nil, "nothing is queued for an agent")
    }

    /// crow#1983: the train merges it, so nothing here does.
    @Test("Where the merge train acts, the click goes to it and merges nothing", arguments: [
        ManualMergeResult.onTrain(prNumber: 7, next: "Crow merges it"),
        .refusedByTrain(gate: .draft, reason: "it is a draft"),
    ])
    func handsOverToTheTrain(answer: ManualMergeResult) async {
        let f = fixture()
        var asked: [(String, String?, UUID?)] = []
        f.coordinator.mergeTrainHandoff = { _, url, _, head, caller in
            asked.append((url, head, caller))
            return answer
        }
        let caller = UUID()
        let result = await f.coordinator.mergePRDirectly(
            sessionID: f.session.id, expectedHeadSha: Host.head, caller: caller)
        #expect(result == answer && !result.offersAgentFallback)
        #expect(asked.count == 1 && asked[0].0 == Self.prURL && asked[0].1 == Host.head && asked[0].2 == caller)
        #expect(f.host.merges.isEmpty && f.host.updates.isEmpty && f.pane.delivered.isEmpty)
    }

    @Test("A running agent gets one line saying its branch is gone")
    func notifiesARunningAgent() async {
        let f = fixture()
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: nil)
        #expect(result == .merged(prNumber: 7, method: .squash, agentNotified: true))
        #expect(f.pane.delivered.count == 1)
        #expect(f.pane.delivered.first?.contains("deleted its branch `feature/x`") == true)
        #expect(f.pane.delivered.first?.hasSuffix("\n") == true)
        // Unpinned by the caller, the merge still pins the head it read.
        #expect(f.host.merges.first?.suffix(2) == ["--match-head-commit", Host.head])
    }

    @Test("An agent exited to a shell: merges, types nothing, holds nothing")
    func mergesWithTheAgentExited() async {
        let f = fixture()
        f.pane.command = "zsh"
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Host.head)
        #expect(result.isMerged)
        #expect(f.pane.delivered.isEmpty, "a shell would run the notice")
        #expect(f.coordinator.held[f.session.id] == nil)
    }

    @Test("An agent at its usage limit: merges, types nothing, holds nothing")
    func mergesWithTheAgentLimited() async {
        let f = fixture()
        f.appState.hookState(for: f.session.id).usageLimit = AgentUsageLimit(detectedAt: Date(), source: .transcript)
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Host.head)
        #expect(result.isMerged)
        #expect(f.pane.delivered.isEmpty)
        #expect(f.coordinator.held[f.session.id] == nil)
    }

    @Test("The repo's method: merge commit when squash is off, rebase when only rebase is on")
    func usesTheReposMethod() async {
        let f = fixture(terminal: false)
        f.host.allowed = (false, true, true)
        #expect(await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: nil)
            == .merged(prNumber: 7, method: .merge, agentNotified: false))
        #expect(f.host.merges.last?.contains("--merge") == true)

        f.host.allowed = (false, false, true)
        #expect(await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: nil)
            == .merged(prNumber: 7, method: .rebase, agentNotified: false))
        #expect(f.host.merges.last?.contains("--rebase") == true)

        f.host.allowed = (false, false, false)
        let none = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: nil)
        #expect(gate(of: none) == .noMergeMethod)
        #expect(f.host.merges.count == 2)
    }

    // MARK: - Refusals

    @Test("Each failing gate refuses and merges nothing", arguments: [
        GateCase(field: "state", value: .string("MERGED"), expected: .notOpen),
        GateCase(field: "isDraft", value: .bool(true), expected: .draft),
        GateCase(field: "headRefOid", value: .string(""), expected: .headUnknown),
        GateCase(field: "mergeable", value: .string("CONFLICTING"), expected: .conflicting),
        GateCase(field: "mergeable", value: .string("UNKNOWN"), expected: .mergeabilityUnknown),
        GateCase(field: "reviewDecision", value: .string("REVIEW_REQUIRED"), expected: .notApproved),
        GateCase(field: "reviewDecision", value: .string(""), expected: .notApproved),
        GateCase(field: "statusCheckRollup", value: .rollup("PENDING"), expected: .checksNotPassing),
        GateCase(field: "statusCheckRollup", value: .rollup(nil), expected: .checksNotPassing),
        GateCase(field: "mergeStateStatus", value: .string("BLOCKED"), expected: .notClean),
        GateCase(field: "mergeStateStatus", value: .string("UNSTABLE"), expected: .notClean),
    ])
    func refusesOnEachGate(_ c: GateCase) async {
        let f = fixture(terminal: false)
        f.host.snapshot[c.field] = c.json
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: nil)
        #expect(gate(of: result) == c.expected, "\(c.testDescription)")
        #expect(f.host.merges.isEmpty)
        #expect(f.host.updates.isEmpty)
    }

    @Test("A head that moved since the card was drawn is refused before any merge call")
    func staleHeadIsRefused() async {
        let f = fixture(terminal: false)
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: "0123456789abcdef")
        #expect(gate(of: result) == .headChanged)
        #expect(result.offersAgentFallback == false, "the operator has to look at the new commits first")
        if case .refused(_, let reason) = result { #expect(reason.contains("changed since you looked")) }
        #expect(f.host.merges.isEmpty)
    }

    @Test("An abbreviated head SHA matches as a prefix, any case, and the merge pins the full head",
          arguments: [String(Host.head.prefix(7)), String(Host.head.prefix(12)), Host.head.uppercased()])
    func abbreviatedHeadMerges(_ sha: String) async {
        let f = fixture(terminal: false)
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: sha)
        #expect(result.isMerged, "\(result)")
        #expect(f.host.merges.first?.suffix(2) == ["--match-head-commit", Host.head])
    }

    @Test("An abbreviated head that isn't a prefix is refused, shown at the length given")
    func abbreviatedStaleHeadIsRefused() async {
        let f = fixture(terminal: false)
        // Same first seven characters as the head, different after.
        let stale = String(Host.head.prefix(7)) + "00000"
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: stale)
        #expect(gate(of: result) == .headChanged)
        if case .refused(_, let reason) = result {
            #expect(reason.contains("its head is now \(Host.head.prefix(12)), not \(stale)"), "\(reason)")
        }
        #expect(f.host.merges.isEmpty)
    }

    @Test("Shorter than seven characters never matches")
    func tooShortHeadIsRefused() {
        let snap = PRMergeSnapshot(number: 7, url: Self.prURL, state: "OPEN", headRefOid: Host.head)
        #expect(!snap.headMatches(String(Host.head.prefix(6))))
        #expect(!snap.headMatches(""))
        #expect(!snap.headMatches("--admin"))
        #expect(snap.headMatches(String(Host.head.prefix(7))))
    }

    @Test("No required reviewers: an approving latest review counts, as on the board")
    func latestApprovalCountsWithoutReviewDecision() async {
        let f = fixture(terminal: false)
        f.host.snapshot["reviewDecision"] = NSNull()
        f.host.snapshot["latestReviews"] = ["nodes": [["state": "COMMENTED"], ["state": "APPROVED"]]]
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Host.head)
        #expect(result.isMerged, "\(result)")
    }

    @Test("No required reviewers: a latest changes-requested review still refuses")
    func latestChangesRequestedRefuses() async {
        let f = fixture(terminal: false)
        f.host.snapshot["reviewDecision"] = ""
        f.host.snapshot["latestReviews"] = ["nodes": [["state": "APPROVED"], ["state": "CHANGES_REQUESTED"]]]
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Host.head)
        #expect(gate(of: result) == .notApproved)
        if case .refused(_, let reason) = result { #expect(reason.contains("changes requested")) }
        #expect(f.host.merges.isEmpty)
    }

    @Test("The review gate agrees with the board's approved status on every combination")
    func reviewGateMatchesTheBoard() {
        let decisions = ["APPROVED", "CHANGES_REQUESTED", "REVIEW_REQUIRED", "", "SOMETHING_NEW"]
        let latest: [[String]] = [[], ["APPROVED"], ["CHANGES_REQUESTED"], ["APPROVED", "CHANGES_REQUESTED"], ["COMMENTED"]]
        for decision in decisions {
            for states in latest {
                let board = PRStatusController.buildPRStatus(from: PRRecord(
                    number: 7, url: Self.prURL, state: "OPEN", mergeable: "MERGEABLE",
                    reviewDecision: decision, checksState: "SUCCESS", latestReviewStates: states))
                let snap = PRMergeSnapshot(
                    number: 7, url: Self.prURL, state: "OPEN", mergeable: "MERGEABLE",
                    mergeStateStatus: "CLEAN", reviewDecision: decision, latestReviewStates: states,
                    checksState: "SUCCESS", headRefOid: Host.head, allowedMergeMethods: [.squash])
                let refusedForReview: Bool
                if case .refuse(.notApproved, _) = ManualMergePolicy.decide(
                    snap, expectedHeadSha: nil, canUpdateBranch: true) {
                    refusedForReview = true
                } else {
                    refusedForReview = false
                }
                #expect(board.isReadyToMerge == !refusedForReview, "decision=\(decision) latest=\(states)")
            }
        }
    }

    @Test("GitHub refusing the pinned head reads as head-changed, not a failure")
    func hostHeadMismatchIsHeadChanged() async {
        let f = fixture(terminal: false)
        f.host.mergeError = ShellRunnerError.nonZeroExit(
            exitCode: 1, output: "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)")
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Host.head)
        #expect(gate(of: result) == .headChanged)
    }

    // MARK: - BEHIND and failures

    @Test("A BEHIND PR gets its branch updated instead of a merge")
    func behindUpdatesTheBranch() async {
        let f = fixture()
        f.host.snapshot["mergeStateStatus"] = "BEHIND"
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Host.head)
        #expect(result == .branchUpdating(prNumber: 7))
        #expect(result.changedHost)
        #expect(f.host.updates == [["gh", "pr", "update-branch", Self.prURL]])
        #expect(f.host.merges.isEmpty)
        #expect(f.pane.delivered.isEmpty, "nothing merged, so nothing to tell the agent")
    }

    @Test("A failing gh merge is reported with its error and offers the agent")
    func mergeFailureIsReported() async {
        let f = fixture()
        f.host.mergeError = ShellRunnerError.nonZeroExit(
            exitCode: 1, output: "X Pull request acme/app#7 is not mergeable: the base branch policy prohibits the merge.")
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Host.head)
        guard case .failed(let reason) = result else {
            Issue.record("expected failed, got \(result)")
            return
        }
        #expect(reason.contains("base branch policy prohibits the merge"))
        #expect(result.offersAgentFallback)
        #expect(f.pane.delivered.isEmpty, "a failed merge sends no notice")
    }

    @Test("A failed snapshot read is a failure, not a merge")
    func snapshotFailure() async {
        let f = fixture(terminal: false)
        f.host.snapshotError = ShellRunnerError.nonZeroExit(exitCode: 1, output: "HTTP 502")
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: nil)
        if case .failed = result {} else { Issue.record("expected failed, got \(result)") }
        #expect(f.host.merges.isEmpty)
    }

    @Test("No PR link: nothing is fetched")
    func noPRLink() async {
        let f = fixture(prLink: false)
        #expect(await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: nil) == .noPRLink)
        #expect(f.host.calls.isEmpty)
    }

    // MARK: - GitLab keeps the prompt

    @Test("A GitLab session doesn't merge directly, and dispatchManual still sends today's prompt")
    func gitLabKeepsThePrompt() async {
        let f = fixture(provider: .gitlab)
        #expect(f.coordinator.supportsDirectMerge(sessionID: f.session.id) == false)
        let direct = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: nil)
        #expect(gate(of: direct) == .unsupported)
        #expect(f.host.calls.isEmpty)

        #expect(f.coordinator.dispatchManual(action: .mergePR, sessionID: f.session.id) == .sent)
        #expect(f.pane.delivered.count == 1)
        #expect(f.pane.delivered.first?.hasPrefix("Merge PR #7") == true || f.pane.delivered.first?.contains("mr merge") == true)
    }

    @Test("Jira-tasked sessions merge with GitHub, like every other code path")
    func jiraFallsBackToGitHub() {
        #expect(AutoRespondCoordinator.codeProvider(for: Session(name: "j", provider: .jira)) == .github)
        #expect(AutoRespondCoordinator.supportsDirectMerge(session: Session(name: "j", provider: .jira)))
        #expect(AutoRespondCoordinator.supportsDirectMerge(session: nil))
    }

    // MARK: - Helpers

    private func gate(of result: ManualMergeResult) -> ManualMergeGate? {
        if case .refused(let gate, _) = result { return gate }
        return nil
    }
}
