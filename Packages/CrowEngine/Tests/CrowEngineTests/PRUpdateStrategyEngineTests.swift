import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// A `CodeBackend` that records `updateBranch` calls and can be told to fail.
/// Only what the merge path reads is meaningful; the rest are inert stubs.
private final class RecordingBackend: CodeBackend, @unchecked Sendable {
    let provider: Provider
    let cliName: String
    let capabilities: Set<CodeCapability>
    private let lock = NSLock()
    private var _updateBranchCalls: [String] = []
    var failUpdateBranch = false
    /// Runs inside `updateBranch`, before it returns or throws: lets a test
    /// observe state while the call is in flight.
    var duringUpdateBranch: (@Sendable () async -> Void)?

    init(provider: Provider = .github, capabilities: Set<CodeCapability> = [.updateBranch]) {
        self.provider = provider
        self.cliName = provider == .gitlab ? "glab" : "gh"
        self.capabilities = capabilities
    }

    var updateBranchCalls: [String] { lock.withLock { _updateBranchCalls } }

    func updateBranch(prURL: String) async throws {
        lock.withLock { _updateBranchCalls.append(prURL) }
        await duringUpdateBranch?()
        if failUpdateBranch { throw ProviderError.unimplemented("simulated update-branch failure") }
    }

    func linkedPR(repo: String, branch: String) async throws -> LinkedPR? { nil }
    func ensureMergeLabel(repo: String) async throws {}
    func listMonitoredPRs() async throws -> MonitoredPRListing {
        MonitoredPRListing(viewerPRs: [], reviewRequests: [], viewerLogin: "")
    }
    func prStates(refs: [PRRef], viewerLogin: String?) async throws -> [PRRef: PRRecord] { [:] }
    func fetchCrowAuthoredCommits(prURL: String, repoSlug: String, prNumber: Int) async throws -> [CommitInfo] { [] }
    func findRecentPRsForBranches(_ candidates: [BranchCandidate]) async throws -> [BranchPRMatch] { [] }
    func enableAutoMerge(prURL: String) async throws {}
    func fetchPRMetadata(prURL: String) async throws -> PRMetadata {
        PRMetadata(title: "", number: 0, headRefName: "", headRefOid: "", baseRefName: "")
    }
}

/// CROW-1544: the `merge` PR update strategy, end to end through the engine
/// pieces that don't need a network: the prompt, the update-branch policy and
/// call, the outcome bookkeeping, the strategy resolver and the RPC patching.
/// A thread-safe boolean a fake backend can set from inside a call.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool { lock.withLock { _value } }
    func set(_ v: Bool) { lock.withLock { _value = v } }
}

@Suite("PR update strategy — merge mode (CROW-1544)")
@MainActor
struct PRUpdateStrategyEngineTests {
    private static let prURL = "https://github.com/corveil/crow/pull/1544"
    private static let mrURL = "https://gitlab.example.com/org/repo/-/merge_requests/45"
    private static let head = "1544beef"

    private static func pr(mergeable: String, mergeStateStatus: String) -> PRRecord {
        PRRecord(
            number: 1544, url: prURL, state: "OPEN",
            mergeable: mergeable, mergeStateStatus: mergeStateStatus,
            reviewDecision: "REVIEW_REQUIRED", isDraft: false,
            headRefName: "feature/x", headRefOid: head, baseRefName: "main",
            repoNameWithOwner: "corveil/crow", labels: [])
    }

    private static var behindOnly: PRRecord { pr(mergeable: "MERGEABLE", mergeStateStatus: "BEHIND") }
    private static var headKey: String { "\(prURL)\n\(head)" }

    /// A tracker with one session holding the PR, counting the two hooks.
    @MainActor
    private final class Harness {
        let state = AppState()
        let tracker: IssueTracker
        let session: Session
        var pushed = 0
        var updates: [PRUpdateStrategy] = []
        var conflictPrompts = 0

        init(strategy: PRUpdateStrategy = .merge) {
            var session = Session(name: "feature/x", kind: .work)
            session.provider = .jira
            self.session = session
            state.sessions = [session]
            state.links[session.id] = [
                SessionLink(sessionID: session.id, label: "PR #1544",
                            url: PRUpdateStrategyEngineTests.prURL, linkType: .pr)
            ]
            let dir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("crow-1544-\(UUID().uuidString)")
            tracker = IssueTracker(appState: state, providerManager: ProviderManager(), store: JSONStore(directory: dir))
            tracker.autoMergeWatcherEnabledProvider = { false }
            tracker.autoRebaseAndResolveConflictsProvider = { true }
            tracker.prUpdateStrategyProvider = { _ in strategy }
            tracker.onAutoRebasePushed = { [unowned self] _, _, _, update in self.pushed += 1; self.updates.append(update) }
            tracker.onAutoRebaseConflicts = { [unowned self] _, _, _ in self.conflictPrompts += 1 }
        }

        func update(_ pr: PRRecord, backend: CodeBackend) async -> RebaseOutcome {
            await tracker.autoRebase.updateByMerging(
                session: session, pr: pr, backend: backend,
                worktreePath: "/nonexistent", branch: "feature/x", head: .origin)
        }
    }

    /// `rebase` mode merges a branch the base was already merged into, so the
    /// notification must be told what happened, not the setting (#1967).
    @Test(arguments: [PRUpdateStrategy.rebase, .merge])
    func thePushedHookSaysWhatWasDoneWhateverTheSetting(_ setting: PRUpdateStrategy) {
        let h = Harness(strategy: setting)
        for outcome in [RebaseOutcome.mergedAndPushed, .rebasedAndPushed] {
            h.tracker.autoRebase.applyUpdateOutcome(outcome, headKey: Self.headKey, session: h.session, pr: Self.behindOnly)
        }
        #expect(h.updates == [.merge, .rebase])
    }

    // MARK: - Acceptance criterion 2: BEHIND-only → update-branch, no prompt

    @Test func behindOnlyPRIsUpdatedWithUpdateBranchAndGetsNoPrompt() async {
        let h = Harness()
        let backend = RecordingBackend()

        let outcome = await h.update(Self.behindOnly, backend: backend)
        #expect(outcome == .mergedAndPushed)
        #expect(backend.updateBranchCalls == [Self.prURL])

        h.tracker.autoRebase.applyUpdateOutcome(outcome, headKey: Self.headKey, session: h.session, pr: Self.behindOnly)
        #expect(h.pushed == 1)
        #expect(h.conflictPrompts == 0)
        #expect(h.state.links[h.session.id]?.first?.autoRebaseConflictHandoff == nil)
    }

    /// Auto-merge's update-branch guard sees the head as handled, so the two
    /// watchers never both update it.
    @Test func updateBranchClaimsTheHeadForAutoMergesGuard() async {
        let h = Harness()
        _ = await h.update(Self.behindOnly, backend: RecordingBackend())
        #expect(h.tracker.autoUpdateBranchAttempted.contains(Self.headKey))
    }

    /// The claim is in place while `update-branch` is in flight, not only
    /// after it returns, so auto-merge can't update the same head meanwhile.
    @Test func headIsClaimedWhileUpdateBranchIsInFlight() async {
        let h = Harness()
        let backend = RecordingBackend()
        let tracker = h.tracker
        let key = Self.headKey
        let claimedDuringCall = LockedFlag()
        backend.duringUpdateBranch = { @MainActor in
            claimedDuringCall.set(tracker.autoUpdateBranchAttempted.contains(key))
        }
        _ = await h.update(Self.behindOnly, backend: backend)
        #expect(claimedDuringCall.value)
    }

    /// A failed update leaves the head OID where it was, so a kept claim would
    /// never clear and auto-merge would skip this head for good. Released, as
    /// auto-merge's own `attemptUpdateBranch` does on failure.
    @Test func failedUpdateBranchReleasesAutoMergesClaim() async {
        let h = Harness()
        let backend = RecordingBackend()
        backend.failUpdateBranch = true
        let outcome = await h.update(Self.behindOnly, backend: backend)
        guard case .failed = outcome else { Issue.record("expected .failed, got \(outcome)"); return }
        #expect(!h.tracker.autoUpdateBranchAttempted.contains(Self.headKey))

        // Still released once auto-rebase has used up its retries.
        for _ in 0..<5 {
            h.tracker.autoRebaseAttempted.insert(Self.headKey)
            _ = await h.update(Self.behindOnly, backend: backend)
            h.tracker.autoRebase.applyUpdateOutcome(
                outcome, headKey: Self.headKey, session: h.session, pr: Self.behindOnly)
        }
        #expect(!h.tracker.autoUpdateBranchAttempted.contains(Self.headKey))
    }

    @Test func failedUpdateBranchIsARetryableFailureNotAPrompt() async {
        let h = Harness()
        let backend = RecordingBackend()
        backend.failUpdateBranch = true

        let outcome = await h.update(Self.behindOnly, backend: backend)
        guard case .failed(let msg) = outcome else {
            Issue.record("expected .failed, got \(outcome)"); return
        }
        #expect(msg.hasPrefix("update-branch failed"))

        h.tracker.autoRebaseAttempted.insert(Self.headKey)
        h.tracker.autoRebase.applyUpdateOutcome(outcome, headKey: Self.headKey, session: h.session, pr: Self.behindOnly)
        #expect(h.conflictPrompts == 0)
        #expect(h.pushed == 0)
        #expect(h.tracker.autoRebaseFailureCounts[Self.headKey] == 1)
        #expect(!h.tracker.autoRebaseAttempted.contains(Self.headKey))
    }

    /// Only a `MERGEABLE` PR on a backend that can do it goes through
    /// update-branch; everything else merges locally.
    @Test func updateBranchPolicy() {
        let can: Set<CodeCapability> = [.updateBranch]
        typealias C = AutoRebaseController
        #expect(C.mergeModeUsesUpdateBranch(pr: Self.behindOnly, capabilities: can))
        #expect(C.mergeModeUsesUpdateBranch(
            pr: Self.pr(mergeable: "MERGEABLE", mergeStateStatus: "BLOCKED"), capabilities: can))
        #expect(!C.mergeModeUsesUpdateBranch(pr: Self.behindOnly, capabilities: []))
        #expect(!C.mergeModeUsesUpdateBranch(
            pr: Self.pr(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY"), capabilities: can))
        #expect(!C.mergeModeUsesUpdateBranch(
            pr: Self.pr(mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN"), capabilities: can))
    }

    /// A CONFLICTING PR never reaches update-branch. (Its local merge runs in
    /// a worktree that doesn't exist here, so it fails before touching git.)
    @Test func conflictingPRDoesNotCallUpdateBranch() async {
        let h = Harness()
        let backend = RecordingBackend()
        let outcome = await h.update(Self.pr(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY"), backend: backend)
        #expect(backend.updateBranchCalls.isEmpty)
        #expect(outcome != .mergedAndPushed)
    }

    // MARK: - Item 5: the conflict hand-off fires only on a real conflict

    /// Every outcome but `.conflicts` must leave the agent alone, in either
    /// mode. `.conflicts` itself only comes from git finding unmerged paths, so
    /// a PR that is merely BEHIND/MERGEABLE can't be prompted.
    @Test func onlyAConflictOutcomePromptsTheAgent() {
        let outcomes: [RebaseOutcome] = [
            .rebasedAndPushed, .mergedAndPushed, .alreadyUpToDate, .dirtyWorktree,
            .outOfSyncWithRemote(.ahead), .outOfSyncWithRemote(.diverged),
            .skipped(.headRefMissing, detail: "gone"), .failed("boom"),
        ]
        for strategy in PRUpdateStrategy.allCases {
            let h = Harness(strategy: strategy)
            for outcome in outcomes {
                h.tracker.autoRebase.applyUpdateOutcome(
                    outcome, headKey: Self.headKey, session: h.session, pr: Self.behindOnly)
            }
            #expect(h.conflictPrompts == 0)
            h.tracker.autoRebase.applyUpdateOutcome(
                .conflicts, headKey: Self.headKey, session: h.session,
                pr: Self.pr(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY"))
            #expect(h.conflictPrompts == 1)
        }
    }

    // MARK: - The fixConflicts prompt

    private func fixConflicts(_ backend: CodeBackend, url: String, number: Int, _ strategy: PRUpdateStrategy) -> String {
        QuickActionPrompts.build(
            action: .fixConflicts, codeBackend: backend, prURL: url, prNumber: number,
            prUpdateStrategy: strategy)
    }

    @Test func mergeModePromptNeverAsksForARebaseOrAForcePush() {
        for (backend, url, number) in [
            (RecordingBackend(provider: .github), Self.prURL, 1544),
            (RecordingBackend(provider: .gitlab), Self.mrURL, 45),
        ] {
            let prompt = fixConflicts(backend, url: url, number: number, .merge)
            #expect(prompt.contains("git fetch origin && git merge origin/<"))
            #expect(prompt.contains("push normally with `git push`"))
            #expect(prompt.contains("Do not rebase or force-push"))
            #expect(!prompt.contains("git rebase"))
            #expect(!prompt.contains("mr rebase"))
            #expect(!prompt.contains("--force"))
            #expect(!prompt.contains("force-with-lease"))
            #expect(prompt.hasPrefix("Crow detected merge conflicts on "))
            #expect(prompt.hasSuffix("\n"))
            #expect(prompt.filter { $0 == "\n" }.count == 1)
        }
        #expect(fixConflicts(RecordingBackend(provider: .gitlab), url: Self.mrURL, number: 45, .merge)
            .contains("origin/<target>"))
    }

    /// Rebase mode, and every caller that doesn't pass a strategy: rebase while
    /// nobody has reviewed, merge once somebody has, so the commits they read
    /// stay on the branch.
    @Test func rebaseModePromptKeepsReviewedCommits() {
        let gh = RecordingBackend(provider: .github), gl = RecordingBackend(provider: .gitlab)
        let github = fixConflicts(gh, url: Self.prURL, number: 1544, .rebase)
        let gitlab = fixConflicts(gl, url: Self.mrURL, number: 45, .rebase)
        #expect(QuickActionPrompts.build(
            action: .fixConflicts, codeBackend: gh, prURL: Self.prURL, prNumber: 1544) == github)
        #expect(github.hasPrefix("Crow detected merge conflicts on PR #1544 (\(Self.prURL)). "))
        #expect(github.contains("With no reviews on the PR, and no earlier merge of the base branch in it (`git log --merges origin/<base>..HEAD`), rebase (`git rebase origin/<base>`)."))
        #expect(github.contains("Otherwise merge (`git merge origin/<base>`)"))
        #expect(gitlab.contains("rebase (`git rebase origin/<target>`)."))
        #expect(gitlab.contains("Otherwise merge (`git merge origin/<target>`)"))
        for prompt in [github, gitlab] {
            #expect(prompt.contains("Push normally after a merge; after a rebase, force-push with `--force-with-lease`."))
            // Crow's rebase can conflict where the host's test merge doesn't, so
            // the host's word alone must not end the turn (#1967 review).
            #expect(prompt.contains("git checkout --detach && git rebase origin/"))
            #expect(prompt.contains("Only if that rebase ran clean and "))
            #expect(!prompt.contains("no longer conflicts, report that and stop"))
            #expect(prompt.filter { $0 == "\n" }.count == 1)
        }
    }

    // MARK: - Resolver

    @Test func resolverUsesTheWorkspaceOwningThePrimaryWorktree() {
        let devRoot = "/dev/root"
        var config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Strict", prUpdateStrategy: .merge),
            WorkspaceInfo(name: "Open"),
        ])
        config.autoRespond.prUpdateStrategy = .rebase
        typealias R = PRUpdateStrategyResolver
        #expect(R.strategy(config: config, primaryWorktreePath: "/dev/root/Strict/crow-1-x", devRoot: devRoot) == .merge)
        #expect(R.strategy(config: config, primaryWorktreePath: "/dev/root/strict/crow-1-x", devRoot: devRoot) == .merge)
        #expect(R.strategy(config: config, primaryWorktreePath: "/dev/root/Open/crow-1-x", devRoot: devRoot) == .rebase)
        #expect(R.strategy(config: config, primaryWorktreePath: "/elsewhere/crow", devRoot: devRoot) == .rebase)
        #expect(R.strategy(config: config, primaryWorktreePath: nil, devRoot: devRoot) == .rebase)
        #expect(R.strategy(config: nil, primaryWorktreePath: "/dev/root/Strict/x", devRoot: devRoot) == .rebase)

        config.autoRespond.prUpdateStrategy = .merge
        #expect(R.strategy(config: config, primaryWorktreePath: "/dev/root/Open/crow-1-x", devRoot: devRoot) == .merge)
    }

    @Test func resolverPrefersThePrimaryWorktree() {
        let state = AppState()
        let id = UUID()
        state.worktrees[id] = [
            SessionWorktree(sessionID: id, repoName: "a", repoPath: "/r", worktreePath: "/dev/root/Open/a", branch: "x"),
            SessionWorktree(sessionID: id, repoName: "b", repoPath: "/r", worktreePath: "/dev/root/Strict/b",
                            branch: "x", isPrimary: true),
        ]
        let config = AppConfig(workspaces: [WorkspaceInfo(name: "Strict", prUpdateStrategy: .merge)])
        #expect(PRUpdateStrategyResolver.strategy(
            forSessionID: id, appState: state, config: config, devRoot: "/dev/root") == .merge)
    }

    // MARK: - RPC patching

    @Test func automationPatchIsStrict() throws {
        #expect(try SettingsRPC.patchPRUpdateStrategy([:], "pr_update_strategy") == nil)
        #expect(try SettingsRPC.patchPRUpdateStrategy(["pr_update_strategy": .null], "pr_update_strategy") == nil)
        #expect(try SettingsRPC.patchPRUpdateStrategy(
            ["pr_update_strategy": .string("merge")], "pr_update_strategy") == .merge)
        #expect(throws: RPCError.self) {
            _ = try SettingsRPC.patchPRUpdateStrategy(["pr_update_strategy": .string("squash")], "pr_update_strategy")
        }
        #expect(throws: RPCError.self) {
            _ = try SettingsRPC.patchPRUpdateStrategy(["pr_update_strategy": .bool(true)], "pr_update_strategy")
        }
    }

    @Test func automationJSONReportsTheStrategy() {
        var config = AppConfig()
        #expect(SettingsRPC.automationJSON(config).objectValue?["auto_respond"]?
            .objectValue?["pr_update_strategy"] == .string("rebase"))
        config.autoRespond.prUpdateStrategy = .merge
        #expect(SettingsRPC.automationJSON(config).objectValue?["auto_respond"]?
            .objectValue?["pr_update_strategy"] == .string("merge"))
    }

    @Test func workspacePatchSetsAndClearsTheOverride() throws {
        var ws = WorkspaceInfo(name: "Acme")
        #expect(WorkspaceRPC.workspaceJSON(ws).objectValue?["pr_update_strategy"] == .null)

        #expect(try WorkspaceRPC.applyPatch(["pr_update_strategy": .string("merge")], to: &ws))
        #expect(ws.prUpdateStrategy == .merge)
        #expect(WorkspaceRPC.workspaceJSON(ws).objectValue?["pr_update_strategy"] == .string("merge"))

        #expect(try WorkspaceRPC.applyPatch(["clear_pr_update_strategy": .bool(true)], to: &ws))
        #expect(ws.prUpdateStrategy == nil)

        #expect(throws: RPCError.self) {
            _ = try WorkspaceRPC.applyPatch(["pr_update_strategy": .string("squash")], to: &ws)
        }
        #expect(WorkspaceRPC.hasAnyField(["pr_update_strategy": .string("rebase")]))
        #expect(WorkspaceRPC.hasAnyField(["clear_pr_update_strategy": .bool(true)]))
    }
}
