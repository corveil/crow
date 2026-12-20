import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// Records the label and comment calls the budget-spent notice makes. The
/// rest of `CodeBackend` is unused. It has no status call at all: crowd never
/// sets `crow/review` when the budget is spent.
private struct RecordingBudgetBackend: CodeBackend, @unchecked Sendable {
    let provider: Provider = .github
    let cliName: String = "gh"
    let capabilities: Set<CodeCapability> = []

    final class Log: @unchecked Sendable {
        var calls: [String] = []
        var comments: [String] = []
    }
    let log = Log()

    func linkedPR(repo: String, branch: String) async throws -> LinkedPR? { nil }
    func ensureMergeLabel(repo: String) async throws {}
    func listMonitoredPRs() async throws -> MonitoredPRListing {
        MonitoredPRListing(viewerPRs: [], reviewRequests: [], viewerLogin: "")
    }
    func prStates(refs: [PRRef], viewerLogin: String?) async throws -> [PRRef: PRRecord] { [:] }
    func fetchCrowAuthoredCommits(prURL: String, repoSlug: String, prNumber: Int) async throws -> [CommitInfo] { [] }
    func findRecentPRsForBranches(_ candidates: [BranchCandidate]) async throws -> [BranchPRMatch] { [] }
    func enableAutoMerge(prURL: String) async throws {}
    func updateBranch(prURL: String) async throws {}
    func fetchPRMetadata(prURL: String) async throws -> PRMetadata {
        PRMetadata(title: "", number: 0, headRefName: "", headRefOid: "", baseRefName: "")
    }
    func ensureLabel(repo: String, name: String, color: String, description: String) async throws {
        log.calls.append("ensure \(repo) \(name)")
    }
    func addLabel(prURL: String, name: String) async throws {
        log.calls.append("add \(name)")
    }
    func commentOnPR(prURL: String, body: String) async throws {
        log.calls.append("comment")
        log.comments.append(body)
    }
}

@Suite("Cross-model review and the round budget in crowd (crow#1816)", .serialized)
@MainActor
struct ReviewRoundsTests {
    private static let devRoot = "/Users/dev/Dev"
    private let prURL = "https://github.com/acme/app/pull/9"

    private func tempStoreDir() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1816-\(UUID().uuidString)")
    }

    /// A work session in workspace `ws` whose primary worktree and `.pr` link
    /// say it owns `prURL`.
    @discardableResult
    private func addWorkSession(
        _ appState: AppState, agent: AgentKind, ws: String = "Acme", prURL: String,
        status: SessionStatus = .active
    ) -> Session {
        var session = Session(name: "work-\(agent.rawValue)", kind: .work, agentKind: agent)
        session.status = status
        appState.sessions.append(session)
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "app", repoPath: "\(Self.devRoot)/\(ws)/app",
            worktreePath: "\(Self.devRoot)/\(ws)/app-9-fix", branch: "feature/fix", isPrimary: true)]
        appState.links[session.id] = [SessionLink(sessionID: session.id, label: "PR #9", url: prURL, linkType: .pr)]
        return session
    }

    private func config(crossModel: Bool) -> AppConfig {
        AppConfig(workspaces: [WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/app"], crossModelReview: crossModel)])
    }

    private func service(_ appState: AppState, dir: URL? = nil) -> SessionService {
        SessionService(store: JSONStore(directory: dir ?? tempStoreDir()), appState: appState)
    }

    /// Run `body` against a fresh service's review controller, keeping the
    /// service alive throughout: the controller holds it `unowned`.
    private func withReview<T>(_ appState: AppState, _ body: (ReviewSessionController) -> T) -> T {
        let svc = service(appState)
        return withExtendedLifetime(svc) { body(svc.review) }
    }

    // MARK: - Which agent reviews

    @Test func onPicksCodexForAClaudeCodeSessionsPR() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let agent = withReview(appState) { $0.reviewAgentKind(
            forPRURL: prURL, config: config(crossModel: true), devRoot: Self.devRoot) }
        #expect(agent == .codex)
    }

    @Test func onPicksClaudeCodeForACodexSessionsPR() {
        let appState = AppState()
        appState.agentsByKind = ["review": .codex]
        addWorkSession(appState, agent: .codex, prURL: prURL)
        let agent = withReview(appState) { $0.reviewAgentKind(
            forPRURL: prURL, config: config(crossModel: true), devRoot: Self.devRoot) }
        #expect(agent == .claudeCode)
    }

    @Test func offKeepsTheConfiguredReviewAgent() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let agent = withReview(appState) { $0.reviewAgentKind(
            forPRURL: prURL, config: config(crossModel: false), devRoot: Self.devRoot) }
        #expect(agent == .claudeCode)
    }

    /// Somebody else's PR (no local work session) gets the configured agent,
    /// with the setting on.
    @Test func noLocalOwnerKeepsTheConfiguredReviewAgent() {
        let appState = AppState()
        appState.agentsByKind = ["review": .cursor]
        addWorkSession(appState, agent: .claudeCode, prURL: "https://github.com/acme/app/pull/10")
        let agent = withReview(appState) { $0.reviewAgentKind(
            forPRURL: prURL, config: config(crossModel: true), devRoot: Self.devRoot) }
        #expect(agent == .cursor)
    }

    /// The owning session's workspace decides, not a workspace that merely
    /// lists the repo: a session in a workspace with the setting off keeps the
    /// configured agent even though another workspace turns it on.
    @Test func theOwningSessionsWorkspaceDecides() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, ws: "Other", prURL: prURL)
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/app"], crossModelReview: true),
            WorkspaceInfo(name: "Other", alwaysInclude: ["acme/app"], crossModelReview: false),
        ])
        let agent = withReview(appState) { $0.reviewAgentKind(forPRURL: prURL, config: config, devRoot: Self.devRoot) }
        #expect(agent == .claudeCode)
    }

    /// A review session's `.pr` link to the PR is not an owner.
    @Test func aReviewSessionIsNotTheOwner() {
        let appState = AppState()
        let review = Session(name: "review-app-9", kind: .review, agentKind: .claudeCode)
        appState.sessions = [review]
        appState.links[review.id] = [SessionLink(sessionID: review.id, label: "PR #9", url: prURL, linkType: .pr)]
        #expect(withReview(appState) { $0.owningWorkSession(forPRURL: prURL) } == nil)
    }

    // MARK: - The round count

    /// The count lands on every `.pr` link to the PR and in `store.json`, so
    /// a crowd restart (a fresh store and state read back from disk) keeps it.
    @Test func roundCountSurvivesARestart() throws {
        let dir = tempStoreDir()
        let appState = AppState()
        let owner = addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let ownerLink = try #require(appState.links[owner.id]?.first)
        let svc = service(appState, dir: dir)
        svc.store.mutate { $0.sessions.append(owner); $0.links.append(ownerLink) }

        svc.review.recordReviewRoundStarted(prURL: prURL, round: 1)
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 2)
        #expect(appState.links[owner.id]?.first?.reviewRounds == ReviewRoundLedger(started: 2))

        // Restart: nothing in memory, everything from disk.
        let reloaded = JSONStore(directory: dir)
        let restartedState = AppState()
        restartedState.sessions = reloaded.data.sessions
        restartedState.links = Dictionary(grouping: reloaded.data.links, by: \.sessionID)
        let restarted = SessionService(store: reloaded, appState: restartedState)
        #expect(restarted.review.reviewRoundLedger(forPRURL: prURL)?.started == 2)
        #expect(restarted.review.reviewRoundGate(prURL: prURL, labels: [], origin: .requested)
            == .start(round: 3, budget: 3))
        // The controllers hold their services `unowned`.
        withExtendedLifetime((svc, restarted)) {}
    }

    /// A review session's link and the owner's agree, and the furthest wins.
    @Test func ledgerIsTheFurthestOnAnyLink() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let review = Session(name: "review-app-9", kind: .review, agentKind: .codex)
        appState.sessions.append(review)
        appState.links[review.id] = [SessionLink(
            sessionID: review.id, label: "PR #9", url: prURL, linkType: .pr,
            reviewRounds: ReviewRoundLedger(started: 2))]
        let svc = service(appState)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.started == 2)
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 3)
        for links in appState.links.values {
            #expect(links.first?.reviewRounds?.started == 3)
        }
        withExtendedLifetime(svc) {}
    }

    // MARK: - Reaching the budget

    /// An automatic review that reaches the budget starts nothing.
    @Test func automaticReviewReachesTheBudget() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        #expect(svc.review.reviewRoundGate(prURL: prURL, labels: [], origin: .requested)
            == .spent(started: 3, budget: 3))
        withExtendedLifetime(svc) {}
    }

    /// So does a self-review.
    @Test func selfReviewReachesTheBudget() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        #expect(svc.review.reviewRoundGate(prURL: prURL, labels: [], origin: .selfReview)
            == .spent(started: 3, budget: 3))
        withExtendedLifetime(svc) {}
    }

    /// `crow start-review` by the operator still starts a round past it.
    @Test func operatorStartsARoundPastTheBudget() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        #expect(svc.review.reviewRoundGate(prURL: prURL, labels: [], origin: .operator)
            == .start(round: 4, budget: 3))
        withExtendedLifetime(svc) {}
    }

    // MARK: - Saying the budget is spent

    /// Past the budget crowd adds `crow:needs-human` and posts the "budget
    /// spent" comment, once. It makes no status call (the backend has none),
    /// so `crow/review` stays unset and the merge gate shut.
    @Test func spentBudgetLabelsAndCommentsOnce() async {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        let backend = RecordingBudgetBackend()

        #expect(!svc.automaticReviewHeld(prURL: prURL, labels: []))
        await svc.review.announceReviewBudgetSpent(
            prURL: prURL, repoSlug: "acme/app", started: 3, budget: 3, backend: backend)
        #expect(backend.log.calls == ["ensure acme/app crow:needs-human", "add crow:needs-human", "comment"])
        #expect(backend.log.comments.first?.contains("**This is not an approval.**") == true)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL) == ReviewRoundLedger(started: 3, spentNoticeBudget: 3))

        // The watcher now drops the PR without a fetch, and a second notice
        // for the same budget posts nothing.
        #expect(svc.automaticReviewHeld(prURL: prURL, labels: []))
        await svc.review.announceReviewBudgetSpent(
            prURL: prURL, repoSlug: "acme/app", started: 3, budget: 3, backend: backend)
        #expect(backend.log.calls.count == 3)

        // `crow:high-risk` raises the budget, so the PR is let through again.
        #expect(!svc.automaticReviewHeld(prURL: prURL, labels: ["crow:high-risk"]))
        withExtendedLifetime(svc) {}
    }

    // MARK: - Round N of M in the prompt

    @Test func claudePromptCarriesTheRound() {
        let prompt = ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: "Fix", repoSlug: "acme/app", prNumber: 9, agentKind: .claudeCode,
            roundArgument: "2/3")
        #expect(prompt == "/crow-review-pr \(prURL) --round 2/3")
    }

    @Test func inlinedCodexPromptCarriesTheRound() {
        let prompt = ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: "Fix", repoSlug: "acme/app", prNumber: 9, agentKind: .codex,
            skillBody: "Review PR $ARGUMENTS now.", roundArgument: "1/5")
        #expect(prompt.contains("Review PR \(prURL) --round 1/5 now."))
    }

    @Test func noRoundLeavesThePromptAsBefore() {
        let prompt = ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: "Fix", repoSlug: "acme/app", prNumber: 9, agentKind: .claudeCode)
        #expect(prompt == "/crow-review-pr \(prURL)")
    }

    /// The SDK brief (a Claude review on the SDK runtime) carries it too.
    @Test func sdkBriefCarriesTheRound() {
        let brief = ReviewSessionController.clonePrompt(
            prURL: prURL, prTitle: "Fix", repoSlug: "acme/app", prNumber: 9, agentKind: .claudeCode,
            reviewBlocking: ReviewSeverity.defaultBlocking, reviewInstructions: nil, inlineSkill: true,
            roundArgument: "3/3", bundledSkill: "Review PR $ARGUMENTS now.")
        #expect(brief.contains("Review PR \(prURL) --round 3/3 now."))
    }

    // MARK: - Self-review candidates carry labels

    @Test func selfReviewCandidatesCarryTheirLabels() {
        let pr = PRRecord(
            number: 9, url: prURL, state: "OPEN", mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
            reviewDecision: "", isDraft: false, headRefName: "feature/fix", headRefOid: "abc123",
            baseRefName: "main", repoNameWithOwner: "acme/app",
            labels: [LabelInfo(name: "crow:high-risk", color: nil)])
        let candidates = SelfReviewKickoff.candidates(
            viewerPRs: [pr], workSessionPRURLs: [prURL], selfReviews: { _ in true })
        #expect(candidates.first?.labels == ["crow:high-risk"])
    }
}
