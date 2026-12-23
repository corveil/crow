import Foundation
import Testing
import CrowCore
import CrowPersistence
@testable import CrowEngine

@Suite("Cross-model review and review rounds in crowd (crow#1816)", .serialized)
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
    /// configured agent, so no round is counted for a review that can't start.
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
        #expect(restarted.review.nextReviewRound(forPRURL: prURL) == 3)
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
        #expect(svc.review.nextReviewRound(forPRURL: prURL) == 4)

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
            prURL: prURL, round: 1, diffLines: 120, origin: .requested)
        #expect(first.baseline == ReviewDiffBaseline(round: 1, lines: 120))
        #expect(!first.growthStop)
        svc.review.recordReviewRoundStarted(prURL: prURL, round: 1, baseline: first.baseline)

        let calm = svc.review.reviewRoundArguments(
            prURL: prURL, round: 2, diffLines: 140, origin: .requested)
        #expect(calm.baseline == ReviewDiffBaseline(round: 1, lines: 120))
        #expect(!calm.growthStop)

        let grown = svc.review.reviewRoundArguments(
            prURL: prURL, round: 2, diffLines: 190, origin: .requested)
        #expect(grown.growthStop)
        #expect(grown.rendered == "--round 2 --diff 190 --baseline 120@1 --growth-stop")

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
            prURL: prURL, round: 2, diffLines: 190, origin: .requested)
        #expect(stopped.growthStop)
        svc.review.recordReviewRoundStarted(
            prURL: prURL, round: 2, baseline: stopped.baseline, replacingBaseline: stopped.replacesBaseline)

        let byHand = svc.review.reviewRoundArguments(
            prURL: prURL, round: 3, diffLines: 190, origin: .operator)
        #expect(!byHand.growthStop)
        #expect(byHand.rendered == "--round 3 --diff 190 --baseline 190@3")
        svc.review.recordReviewRoundStarted(
            prURL: prURL, round: 3, baseline: byHand.baseline, replacingBaseline: byHand.replacesBaseline)
        #expect(svc.review.reviewRoundLedger(forPRURL: prURL)?.baseline == ReviewDiffBaseline(round: 3, lines: 190))

        // Later rounds measure from the operator's round: +30 lines is calm,
        // +50 lines (26%) stops again. An MCP round doesn't re-baseline.
        let calm = svc.review.reviewRoundArguments(
            prURL: prURL, round: 4, diffLines: 220, origin: .requested)
        #expect(!calm.growthStop)
        let regrown = svc.review.reviewRoundArguments(prURL: prURL, round: 4, diffLines: 240, origin: .mcp)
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
            prURL: prURL, round: 2, diffLines: 500, origin: .requested)
        #expect(second.baseline == ReviewDiffBaseline(round: 2, lines: 500))
        #expect(!second.growthStop)
        #expect(second.rendered == "--round 2 --diff 500 --baseline 500@2")

        // GitHub didn't report a size: no --diff, no --baseline, no stop.
        let unknown = svc.review.reviewRoundArguments(
            prURL: prURL, round: 2, diffLines: nil, origin: .requested)
        #expect(unknown.rendered == "--round 2")
        withExtendedLifetime(svc) {}
    }

    /// crow#1917: nothing caps the rounds. However many a PR has had, also one
    /// the removed budget had stopped, the next one starts and is told only
    /// its number.
    @Test(arguments: [3, 50])
    func everyRoundStartsHoweverManyAPRHasHad(started: Int) throws {
        let dir = tempStoreDir()
        let stored = Data(#"{"started": \#(started), "spentNoticeBudget": 3, "baseline": {"round": 1, "lines": 120}}"#.utf8)
        let ledger = try JSONDecoder().decode(ReviewRoundLedger.self, from: stored)
        let svc = service(AppState(), dir: dir)
        svc.store.mutate { $0.reviewRounds = [prURL: ledger] }
        let round = svc.review.nextReviewRound(forPRURL: prURL)
        #expect(round == started + 1)
        for origin in [ReviewKickoffOrigin.requested, .selfReview, .mcp, .agent] {
            let arguments = svc.review.reviewRoundArguments(
                prURL: prURL, round: round, diffLines: 130, origin: origin)
            #expect(arguments.rendered == "--round \(started + 1) --diff 130 --baseline 120@1")
        }
        withExtendedLifetime(svc) {}
    }

    // MARK: - The round in the prompt

    @Test func claudePromptCarriesTheRound() {
        let prompt = ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: "Fix", repoSlug: "acme/app", prNumber: 9, agentKind: .claudeCode,
            roundArguments: "--round 2 --diff 190 --baseline 120@1 --growth-stop")
        #expect(prompt == "/crow-review-pr \(prURL) --round 2 --diff 190 --baseline 120@1 --growth-stop")
    }

    @Test func inlinedCodexPromptCarriesTheRound() {
        let prompt = ReviewSessionController.buildReviewPrompt(
            prURL: prURL, prTitle: "Fix", repoSlug: "acme/app", prNumber: 9, agentKind: .codex,
            skillBody: "Review PR $ARGUMENTS now.", roundArguments: "--round 1 --diff 80 --baseline 80@1")
        #expect(prompt.contains("Review PR \(prURL) --round 1 --diff 80 --baseline 80@1 now."))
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
            roundArguments: "--round 3", bundledSkill: "Review PR $ARGUMENTS now.")
        #expect(brief.contains("Review PR \(prURL) --round 3 now."))
    }
}
