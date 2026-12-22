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
        /// Fail the label add (no triage rights) or the comment.
        var failLabel = false
        var failComment = false
    }
    struct Refused: Error {}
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
        if log.failLabel { throw Refused() }
    }
    func commentOnPR(prURL: String, body: String) async throws {
        log.calls.append("comment")
        if log.failComment { throw Refused() }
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
            forPRURL: prURL, config: config(crossModel: true), devRoot: Self.devRoot, canLaunch: { _ in true }) }
        #expect(agent == .codex)
    }

    /// A counterpart that can't launch here (Codex not installed) leaves the
    /// configured agent, so the round isn't spent on a review that can't start.
    @Test func aCounterpartThatCantLaunchKeepsTheConfiguredAgent() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        var asked: [AgentKind] = []
        let agent = withReview(appState) { $0.reviewAgentKind(
            forPRURL: prURL, config: config(crossModel: true), devRoot: Self.devRoot,
            canLaunch: { asked.append($0); return false }) }
        #expect(agent == .claudeCode)
        #expect(asked == [.codex])
    }

    @Test func onPicksClaudeCodeForACodexSessionsPR() {
        let appState = AppState()
        appState.agentsByKind = ["review": .codex]
        addWorkSession(appState, agent: .codex, prURL: prURL)
        let agent = withReview(appState) { $0.reviewAgentKind(
            forPRURL: prURL, config: config(crossModel: true), devRoot: Self.devRoot, canLaunch: { _ in true }) }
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
        #expect(appState.links[owner.id]?.first?.reviewRounds?.started == 2)
        #expect(appState.links[owner.id]?.first?.reviewRounds?.updatedAt != nil)

        // Restart: nothing in memory, everything from disk.
        let reloaded = JSONStore(directory: dir)
        let restartedState = AppState()
        restartedState.sessions = reloaded.data.sessions
        restartedState.links = Dictionary(grouping: reloaded.data.links, by: \.sessionID)
        let restarted = SessionService(store: reloaded, appState: restartedState)
        #expect(reloaded.data.reviewRounds?[prURL]?.started == 2)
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

    /// The retention reaper deletes every review session of somebody else's
    /// PR, links and all. The store's per-PR copy keeps the count, so the
    /// author's next push a day later doesn't start again at round 1.
    @Test func roundCountSurvivesTheReaperDeletingEverySession() throws {
        let dir = tempStoreDir()
        let appState = AppState()
        let review = Session(name: "review-app-9", kind: .review, agentKind: .claudeCode)
        let link = SessionLink(sessionID: review.id, label: "PR #9", url: prURL, linkType: .pr)
        appState.sessions = [review]
        appState.links[review.id] = [link]
        let svc = service(appState, dir: dir)
        svc.store.mutate { $0.sessions.append(review); $0.links.append(link) }
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }

        // The reaper: the session and its links are gone, in memory and on disk.
        appState.sessions = []
        appState.links = [:]
        svc.store.mutate { data in
            data.sessions.removeAll()
            data.links.removeAll()
        }
        #expect(svc.review.reviewRoundGate(prURL: prURL, labels: [], origin: .requested)
            == .spent(started: 3, budget: 3))

        // And after a restart.
        let restarted = SessionService(store: JSONStore(directory: dir), appState: AppState())
        #expect(restarted.review.reviewRoundLedger(forPRURL: prURL)?.started == 3)
        withExtendedLifetime((svc, restarted)) {}
    }

    // MARK: - The growth stop's baseline

    /// Round 1 records the PR's diff size; round 2 measures from it, and
    /// crowd decides the stop. Nothing is read from the PR body.
    @Test func roundOneRecordsTheBaselineAndLaterRoundsMeasureFromIt() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        let first = svc.review.reviewRoundArguments(
            prURL: prURL, round: 1, budget: 3, diffLines: 120, origin: .requested)
        #expect(first.baseline == ReviewDiffBaseline(round: 1, lines: 120))
        #expect(!first.growthStop)
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 1, baseline: first.baseline)

        let calm = svc.review.reviewRoundArguments(
            prURL: prURL, round: 2, budget: 3, diffLines: 140, origin: .requested)
        #expect(calm.baseline == ReviewDiffBaseline(round: 1, lines: 120))
        #expect(!calm.growthStop)

        let grown = svc.review.reviewRoundArguments(
            prURL: prURL, round: 2, budget: 3, diffLines: 190, origin: .requested)
        #expect(grown.growthStop)
        #expect(grown.rendered == "--round 2/3 --diff 190 --baseline 120@1 --growth-stop")

        // An automatic round never moves the baseline.
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 2, baseline: grown.baseline)
        svc.review.recordReviewRoundStarted(
            prURL: prURL, round: 3, baseline: ReviewDiffBaseline(round: 3, lines: 400))
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.baseline == ReviewDiffBaseline(round: 1, lines: 120))
        withExtendedLifetime(svc) {}
    }

    /// The way past a growth stop: a round the operator starts takes the
    /// PR's size then as the new baseline, gets no stop (so it can approve),
    /// and later automatic rounds measure from it.
    @Test func anOperatorRoundReplacesTheBaseline() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        svc.review.recordReviewRoundStarted(
            prURL: prURL, round: 1, baseline: ReviewDiffBaseline(round: 1, lines: 120))
        let stopped = svc.review.reviewRoundArguments(
            prURL: prURL, round: 2, budget: 3, diffLines: 190, origin: .requested)
        #expect(stopped.growthStop)
        svc.review.recordReviewRoundStarted(
            prURL: prURL, round: 2, baseline: stopped.baseline, replacingBaseline: stopped.replacesBaseline)

        let byHand = svc.review.reviewRoundArguments(
            prURL: prURL, round: 3, budget: 3, diffLines: 190, origin: .operator)
        #expect(!byHand.growthStop)
        #expect(byHand.rendered == "--round 3/3 --diff 190 --baseline 190@3")
        svc.review.recordReviewRoundStarted(
            prURL: prURL, round: 3, baseline: byHand.baseline, replacingBaseline: byHand.replacesBaseline)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.baseline == ReviewDiffBaseline(round: 3, lines: 190))

        // Later rounds measure from the operator's round: +30 lines is calm,
        // +50 lines (26%) stops again. An MCP round doesn't re-baseline.
        let calm = svc.review.reviewRoundArguments(
            prURL: prURL, round: 4, budget: 5, diffLines: 220, origin: .requested)
        #expect(!calm.growthStop)
        let regrown = svc.review.reviewRoundArguments(prURL: prURL, round: 4, budget: 5, diffLines: 240, origin: .mcp)
        #expect(regrown.growthStop)
        #expect(regrown.baseline == ReviewDiffBaseline(round: 3, lines: 190))
        #expect(!regrown.replacesBaseline)
        withExtendedLifetime(svc) {}
    }

    /// The store's per-PR map drops a PR Crow hasn't written for 90 days, on
    /// the next write to any PR, so `store.json` doesn't grow forever.
    @Test func staleStoreRecordsArePrunedOnTheNextWrite() {
        let appState = AppState()
        let svc = service(appState)
        let now = Date()
        let day: TimeInterval = 24 * 60 * 60
        let old = "https://github.com/acme/app/pull/1"
        let recent = "https://github.com/acme/app/pull/2"
        svc.store.mutate { data in
            data.reviewRounds = [
                old: ReviewRoundLedger(started: 3, updatedAt: now.addingTimeInterval(-91 * day)),
                recent: ReviewRoundLedger(started: 1, updatedAt: now.addingTimeInterval(-10 * day)),
            ]
        }
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 1, now: now)
        #expect(Set(svc.store.data.reviewRounds?.keys.map { $0 } ?? []) == [recent, prURL])
        #expect(svc.store.data.reviewRounds?[prURL]?.updatedAt == now)
        withExtendedLifetime(svc) {}
    }

    /// A PR whose first rounds ran before Crow recorded sizes gets its
    /// baseline from the first round Crow can measure, labeled with that
    /// round, and no stop in it: an unknown baseline is never "no growth".
    @Test func aPRWithNoBaselineMeasuresFromTheFirstRoundCrowCan() {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 1)
        let second = svc.review.reviewRoundArguments(
            prURL: prURL, round: 2, budget: 3, diffLines: 500, origin: .requested)
        #expect(second.baseline == ReviewDiffBaseline(round: 2, lines: 500))
        #expect(!second.growthStop)
        #expect(second.rendered == "--round 2/3 --diff 500 --baseline 500@2")

        // GitHub didn't report a size: no --diff, no --baseline, no stop.
        let unknown = svc.review.reviewRoundArguments(
            prURL: prURL, round: 2, budget: 3, diffLines: nil, origin: .requested)
        #expect(unknown.rendered == "--round 2/3")
        withExtendedLifetime(svc) {}
    }

    // MARK: - Gate, then retire (what createReviewSession calls)

    /// Past the budget, an automatic kickoff says so and does not retire the
    /// round that is there.
    @Test func aRefusedKickoffDoesNotRetireTheStaleRound() async {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        let backend = RecordingBudgetBackend()
        var retired = 0
        let opened = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .requested, backend: backend,
            retireStaleRound: { retired += 1 })
        #expect(opened == nil)
        #expect(retired == 0)
        #expect(backend.log.calls.contains("add crow:needs-human"))
        withExtendedLifetime(svc) {}
    }

    /// Within the budget, and for the operator past it, the stale round is
    /// retired and the next round returned. Opening counts nothing: the
    /// round is recorded only once its session exists.
    @Test func anOpenedRoundRetiresTheStaleRound() async {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 1)
        var retired = 0
        let opened = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .requested, backend: nil,
            retireStaleRound: { retired += 1 })
        #expect(opened?.round == 2)
        #expect(opened?.budget == 3)
        #expect(retired == 1)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.started == 1)

        for round in 2...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        let byHand = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .operator, backend: nil,
            retireStaleRound: { retired += 1 })
        #expect(byHand?.round == 4)
        #expect(retired == 2)
        withExtendedLifetime(svc) {}
    }

    /// crow#1885: a workspace with `--review-round-budget 2` refuses the
    /// third automatic round, adds `crow:needs-human`, and the comment says
    /// 2 rounds and names the workspace's high-risk budget.
    @Test func aWorkspaceBudgetOfTwoRefusesTheThirdAutomaticRound() async {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        let limits = ReviewRoundBudget.Limits(standard: 2, highRisk: nil)
        let backend = RecordingBudgetBackend()
        var retired = 0
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 1)
        let second = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .requested, limits: limits,
            backend: backend, retireStaleRound: { retired += 1 })
        #expect(second?.round == 2)
        #expect(second?.budget == 2)
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 2)

        let third = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .selfReview, limits: limits,
            backend: backend, retireStaleRound: { retired += 1 })
        #expect(third == nil)
        #expect(retired == 1)
        #expect(backend.log.calls.contains("add crow:needs-human"))
        #expect(backend.log.comments.count == 1)
        #expect(backend.log.comments.first?.contains("has started 2 review rounds on this pull request, and its budget is 2") == true)
        #expect(backend.log.comments.first?.contains("gets a budget of 5 when") == true)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.spentNoticeBudget == 2)
        // Held under the workspace's limits, not under Crow's defaults.
        #expect(svc.review.automaticReviewHeld(prURL: prURL, labels: [], limits: limits))
        #expect(!svc.review.automaticReviewHeld(prURL: prURL, labels: []))

        // The operator's rounds stay unbound.
        let byHand = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .operator, limits: limits,
            backend: backend, retireStaleRound: { retired += 1 })
        #expect(byHand?.round == 3)
        withExtendedLifetime(svc) {}
    }

    // MARK: - The budget is off (crow#1894)

    /// With no limits (the workspace has the budget off, or none claims the
    /// repo), every origin starts a round past 3, and past 5 on a high-risk
    /// PR, with no hold, label or comment.
    @Test(arguments: [ReviewKickoffOrigin.requested, .selfReview, .mcp])
    func withTheBudgetOffEveryRoundStarts(origin: ReviewKickoffOrigin) async {
        let config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Acme", alwaysInclude: ["acme/app"], reviewRoundBudget: 2),
        ])
        for (slug, labels, started) in [
            ("acme/app", [], 3), ("acme/app", ["crow:high-risk"], 5), ("nobody/claims", [], 3),
        ] as [(String, [String], Int)] {
            let appState = AppState()
            addWorkSession(appState, agent: .claudeCode, prURL: prURL)
            let svc = service(appState)
            for round in 1...started {
                svc.review.recordReviewRoundStarted(prURL: prURL, round: round, budgeted: false)
            }
            let limits = config.reviewRoundLimits(forRepoSlug: slug)
            let backend = RecordingBudgetBackend()
            #expect(!svc.automaticReviewHeld(prURL: prURL, labels: labels, limits: limits))
            let opened = await svc.review.openReviewRound(
                prURL: prURL, repoSlug: slug, labels: labels, origin: origin, limits: limits,
                backend: backend, retireStaleRound: {})
            #expect(opened?.round == started + 1)
            #expect(opened != nil && opened?.budget == nil)
            #expect(backend.log.calls.isEmpty)
            withExtendedLifetime(svc) {}
        }
    }

    /// Rounds count while the budget is off, so turning it on refuses the
    /// next automatic round of a PR that has already used it.
    @Test func turningTheBudgetOnCountsTheRoundsAPRHasHad() async {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...4 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round, budgeted: false) }
        let on = WorkspaceInfo(name: "Acme", reviewRoundBudgetEnabled: true).reviewRoundLimits
        let backend = RecordingBudgetBackend()
        let opened = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .requested, limits: on,
            backend: backend, retireStaleRound: {})
        #expect(opened == nil)
        #expect(backend.log.comments.count == 1)
        #expect(backend.log.calls.contains("add crow:needs-human"))
        withExtendedLifetime(svc) {}
    }

    /// Turning it off frees a PR held as spent. If it comes back on after more
    /// rounds, Crow says the budget is spent again instead of stopping in
    /// silence.
    @Test func turningTheBudgetOffFreesAHeldPR() async {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        let backend = RecordingBudgetBackend()
        await svc.review.announceReviewBudgetSpent(
            prURL: prURL, repoSlug: "acme/app", started: 3, budget: 3, backend: backend)
        #expect(svc.automaticReviewHeld(prURL: prURL, labels: [], limits: .default))

        #expect(!svc.automaticReviewHeld(prURL: prURL, labels: [], limits: nil))
        let opened = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .requested, limits: nil,
            backend: backend, retireStaleRound: {})
        #expect(opened?.round == 4)
        #expect(backend.log.comments.count == 1)
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 4, budgeted: false)

        #expect(!svc.automaticReviewHeld(prURL: prURL, labels: [], limits: .default))
        let refused = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .requested, limits: .default,
            backend: backend, retireStaleRound: {})
        #expect(refused == nil)
        #expect(backend.log.comments.count == 2)
        #expect(backend.log.comments.last?.contains("has started 4 review rounds") == true)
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

    /// An agent's MCP `start_review` is bound too: past the budget it starts
    /// nothing, retires nothing, and says so on the PR.
    @Test func anMCPKickoffIsBoundByTheBudget() async {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        let backend = RecordingBudgetBackend()
        var retired = 0
        let opened = await svc.review.openReviewRound(
            prURL: prURL, repoSlug: "acme/app", labels: [], origin: .mcp, backend: backend,
            retireStaleRound: { retired += 1 })
        #expect(opened == nil)
        #expect(retired == 0)
        #expect(backend.log.calls.contains("comment"))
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
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.started == 3)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.spentNoticeBudget == 3)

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

    /// A comment that fails to post isn't recorded as said: the PR is held
    /// for an hour so the poll doesn't hammer `gh`, then the notice is tried
    /// again, and recorded once it posts.
    @Test func aFailedNoticeIsRetriedAndHoldsMeanwhile() async {
        let appState = AppState()
        addWorkSession(appState, agent: .claudeCode, prURL: prURL)
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        let backend = RecordingBudgetBackend()
        backend.log.failComment = true
        let start = Date()
        let interval = ReviewRoundBudget.noticeRetryInterval

        await svc.review.announceReviewBudgetSpent(
            prURL: prURL, repoSlug: "acme/app", started: 3, budget: 3, backend: backend, now: start)
        #expect(backend.log.calls == ["ensure acme/app crow:needs-human", "add crow:needs-human", "comment"])
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.spentNoticeBudget == nil)
        // Held until the retry, and a kickoff meanwhile calls nothing.
        #expect(svc.review.automaticReviewHeld(prURL: prURL, labels: [], now: start.addingTimeInterval(60)))
        await svc.review.announceReviewBudgetSpent(
            prURL: prURL, repoSlug: "acme/app", started: 3, budget: 3, backend: backend,
            now: start.addingTimeInterval(60))
        #expect(backend.log.calls.count == 3)

        // After the retry time the kickoff goes through and tries again.
        let later = start.addingTimeInterval(interval + 1)
        #expect(!svc.review.automaticReviewHeld(prURL: prURL, labels: [], now: later))
        backend.log.failComment = false
        await svc.review.announceReviewBudgetSpent(
            prURL: prURL, repoSlug: "acme/app", started: 3, budget: 3, backend: backend, now: later)
        #expect(backend.log.calls.count == 6)
        #expect(backend.log.comments.count == 1)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.spentNoticeBudget == 3)
        #expect(svc.review.automaticReviewHeld(prURL: prURL, labels: [], now: later))
        withExtendedLifetime(svc) {}
    }

    /// A label Crow can't add (no triage rights on someone else's repo)
    /// doesn't stop the comment, which doesn't claim the label.
    @Test func aLabelThatCantBeAddedStillComments() async {
        let appState = AppState()
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        let backend = RecordingBudgetBackend()
        backend.log.failLabel = true
        await svc.review.announceReviewBudgetSpent(
            prURL: prURL, repoSlug: "acme/app", started: 3, budget: 3, backend: backend)
        #expect(backend.log.comments.count == 1)
        #expect(backend.log.comments.first?.contains("could not label the PR") == true)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.spentNoticeBudget == 3)
        withExtendedLifetime(svc) {}
    }

    /// With no code backend nothing could ever post, so the notice is
    /// recorded at once rather than retried forever.
    @Test func noBackendRecordsTheNotice() async {
        let appState = AppState()
        let svc = service(appState)
        for round in 1...3 { svc.review.recordReviewRoundStarted(prURL: prURL, round: round) }
        await svc.review.announceReviewBudgetSpent(
            prURL: prURL, repoSlug: "acme/app", started: 3, budget: 3, backend: nil)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.spentNoticeBudget == 3)
        withExtendedLifetime(svc) {}
    }

    // MARK: - Round N of M in the prompt

    @Test func claudePromptCarriesTheRound() {
        let prompt = ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: "Fix", repoSlug: "acme/app", prNumber: 9, agentKind: .claudeCode,
            roundArguments: "--round 2/3 --diff 190 --baseline 120@1 --growth-stop")
        #expect(prompt == "/crow-review-pr \(prURL) --round 2/3 --diff 190 --baseline 120@1 --growth-stop")
    }

    @Test func inlinedCodexPromptCarriesTheRound() {
        let prompt = ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: "Fix", repoSlug: "acme/app", prNumber: 9, agentKind: .codex,
            skillBody: "Review PR $ARGUMENTS now.", roundArguments: "--round 1/5 --diff 80 --baseline 80@1")
        #expect(prompt.contains("Review PR \(prURL) --round 1/5 --diff 80 --baseline 80@1 now."))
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
            roundArguments: "--round 3/3", bundledSkill: "Review PR $ARGUMENTS now.")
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
