import CrowCore
import CrowEngine
import CrowIPC
import Foundation
import Testing
@testable import CrowDaemon

/// Auto-adopt of second PRs (crow#1833): ``SecondPRAutoAdopter`` with its
/// spawn, config, git and notifier injected. Nothing here reaches git, GitHub
/// or an agent (ADR 0012); `spawn-child` itself is covered by
/// `ChildSpawnRPCTakeoverTests` and CrowEngine's `ChildSpawnRunnerTests`.
@Suite("Second-PR auto-adopt (crow#1833)")
@MainActor
struct SecondPRAutoAdoptTests {
    static let own = "https://github.com/acme/app/pull/10"
    static let infra = "https://github.com/acme/infra/pull/42"
    static let tools = "https://github.com/acme/tools/pull/7"
    static let primaryPath = "/dev/Corveil/app"

    /// What the fake `spawn-child` was asked, and what it answers.
    final class FakeSpawn: @unchecked Sendable {
        var requests: [ChildSpawnRequest] = []
        var answer: (ChildSpawnRequest) throws -> [String: JSONValue] = { request in
            ["session_id": .string("child"), "agent_started": .bool(true),
             "parent_session_id": .string(request.parentSessionID?.uuidString ?? "")]
        }
        /// Runs while a spawn is in flight, as the operator could.
        var during: (@MainActor (ChildSpawnRequest) -> Void)?
        /// Holds the first spawn until ``release()``.
        var holdFirst = false
        private var held: CheckedContinuation<Void, Never>?
        var isHolding: Bool { held != nil }
        func hold() async { await withCheckedContinuation { held = $0 } }
        func release() {
            held?.resume()
            held = nil
        }
    }

    final class Notices: @unchecked Sendable {
        var sent: [(sessionID: UUID, key: String, text: String)] = []
        var delivery: AgentNoticeDelivery = .sent
    }

    /// The primary worktree's branch and origin, as git would answer.
    final class FakeGit: @unchecked Sendable {
        var head = "feature/app"
        var origin = "git@github.com:acme/app.git"
        var calls: [[String]] = []
    }

    struct Fixture {
        let appState: AppState
        let parent: Session
        let spawn: FakeSpawn
        let notices: Notices
        let git: FakeGit
        let retried: Retried
        let adopter: SecondPRAutoAdopter
    }

    final class Retried: @unchecked Sendable { var offers: [SessionPROffer] = [] }

    private static func config(flag: Bool = true, autoAdopt: Bool = true) -> AppConfig {
        var config = AppConfig()
        if flag { try! ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config) }
        config.threads.children.autoAdopt = autoAdopt
        return config
    }

    private static func offer(_ url: String, to session: Session, branch: String = "feature/second") -> SessionPROffer {
        let parts = url.split(separator: "/")
        return SessionPROffer(
            sessionID: session.id, url: url, number: Int(parts.last ?? "") ?? 0,
            repo: "\(parts[2])/\(parts[3])", branch: branch, reasons: [.worktree], since: Date())
    }

    /// A parent holding its own PR, on `feature/app` in its primary worktree.
    private func fixture(
        config: AppConfig = Self.config(), offers: [String] = [Self.infra], ownPR: Bool = true
    ) -> Fixture {
        let appState = AppState()
        let parent = Session(name: "app-work", kind: .work)
        appState.sessions = [parent]
        if ownPR {
            appState.links[parent.id] = [SessionLink(sessionID: parent.id, label: "PR #10", url: Self.own, linkType: .pr)]
        }
        appState.worktrees[parent.id] = [SessionWorktree(
            sessionID: parent.id, repoName: "app", repoPath: Self.primaryPath, worktreePath: Self.primaryPath,
            branch: "feature/app", isPrimary: true)]
        appState.prOffers[parent.id] = offers.map { Self.offer($0, to: parent) }
        let spawn = FakeSpawn()
        let notices = Notices()
        let git = FakeGit()
        let retried = Retried()
        let adopter = SecondPRAutoAdopter(
            appState: appState,
            loadConfig: { config },
            spawn: { request, _ in
                spawn.requests.append(request)
                if spawn.holdFirst, spawn.requests.count == 1 { await spawn.hold() }
                if let during = spawn.during { await MainActor.run { during(request) } }
                return try spawn.answer(request)
            },
            notifyAgent: { id, key, text in
                notices.sent.append((id, key, text))
                return notices.delivery
            },
            git: { args, _ in
                git.calls.append(args)
                switch args.first {
                case "rev-parse": return .success(git.head + "\n")
                case "remote": return .success(git.origin + "\n")
                default: return .failure(StartWorkIOError("unexpected git \(args)"))
                }
            },
            retryLater: { retried.offers.append($0) })
        return Fixture(
            appState: appState, parent: parent, spawn: spawn, notices: notices, git: git, retried: retried,
            adopter: adopter)
    }

    /// A setting turned off between the poll that handed the offer over and
    /// its turn: no spawn, so the offer is handed back and hasn't used its
    /// one try; the next poll with the settings on hands it over again.
    @Test func withTheTrialOffNothingIsSpawned() async {
        let f = fixture(config: Self.config(flag: false))
        let offers = f.appState.prOffers[f.parent.id] ?? []
        let outcomes = await f.adopter.adopt(offers)
        #expect(outcomes == [.skipped("the threads.children trial is off")])
        #expect(f.spawn.requests.isEmpty)
        #expect(f.retried.offers == offers)
    }

    @Test func withAutoAdoptOffNothingIsSpawned() async {
        let f = fixture(config: Self.config(autoAdopt: false))
        let offers = f.appState.prOffers[f.parent.id] ?? []
        let outcomes = await f.adopter.adopt(offers)
        #expect(outcomes == [.skipped("threads.children.autoAdopt is off")])
        #expect(f.spawn.requests.isEmpty)
        #expect(f.retried.offers == offers)
    }

    @Test func eachOfferIsSpawnedWithItsSessionAsParentAndItsPR() async {
        let f = fixture(offers: [Self.infra, Self.tools])
        let outcomes = await f.adopter.adopt(f.appState.prOffers[f.parent.id] ?? [])
        #expect(f.spawn.requests == [
            ChildSpawnRequest(parentSessionID: f.parent.id, work: .pr(url: Self.infra)),
            ChildSpawnRequest(parentSessionID: f.parent.id, work: .pr(url: Self.tools)),
        ])
        #expect(outcomes == [
            .adopted(childID: "child", agentStarted: true, parentNotice: nil),
            .adopted(childID: "child", agentStarted: true, parentNotice: nil),
        ])
        // No takeover, no notice; a spawn uses up each offer's try.
        #expect(f.notices.sent.isEmpty)
        #expect(f.retried.offers.isEmpty)
    }

    /// A session with worktrees in two repos opens its first PR from the
    /// second one; a poll before its `add-link --type pr` offers it. That
    /// PR is the session's own, so it is never adopted unattended.
    @Test func aSessionsFirstPRIsNeverAdopted() async throws {
        let f = fixture(ownPR: false)
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        #expect(await f.adopter.adopt(offer) == .skipped("the session has no PR of its own yet"))
        #expect(f.spawn.requests.isEmpty)
        // Its own PR is the offered one: still not "another".
        f.appState.links[f.parent.id] = [SessionLink(
            sessionID: f.parent.id, label: "PR #42", url: Self.infra, linkType: .pr)]
        #expect(await f.adopter.adopt(offer) == .skipped("the session has no PR of its own yet"))
        #expect(f.spawn.requests.isEmpty)
        // Handed back each time, so it is adopted once the session holds a PR.
        #expect(f.retried.offers == [offer, offer])
    }

    /// The agent opened its second PR on a new branch in its primary
    /// worktree: `spawn-child` would refuse, so auto-adopt waits and asks to
    /// be handed the offer again, then spawns once the parent switched back.
    @Test func aBranchCheckedOutInTheParentsPrimaryWorktreeWaits() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        f.git.head = "feature/second"
        f.git.origin = "https://github.com/ACME/infra.git"
        let outcome = await f.adopter.adopt(offer)
        guard case .deferred(let reason) = outcome else {
            Issue.record("expected to wait, got \(outcome)")
            return
        }
        #expect(reason.contains(Self.primaryPath))
        #expect(f.spawn.requests.isEmpty)
        #expect(f.retried.offers == [offer])

        f.git.head = "feature/app"
        #expect(await f.adopter.adopt(offer) == .adopted(childID: "child", agentStarted: true, parentNotice: nil))
        #expect(f.spawn.requests.count == 1)
        #expect(f.retried.offers.count == 1)
    }

    /// A multi-repo session's worktrees often share one branch name: the
    /// primary worktree in another repo on that name doesn't block.
    @Test func theSameBranchNameInAnotherRepoDoesNotWait() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        f.git.head = "feature/second"
        f.git.origin = "git@github.com:acme/app.git"
        #expect(await f.adopter.adopt(offer) == .adopted(childID: "child", agentStarted: true, parentNotice: nil))
        #expect(f.retried.offers.isEmpty)
    }

    /// The operator answers the second card while the first spawn runs.
    @Test func anOfferDismissedWhileAnEarlierSpawnRunsIsNotSpawned() async throws {
        let f = fixture(offers: [Self.infra, Self.tools])
        let offers = f.appState.prOffers[f.parent.id] ?? []
        let toolsKey = try #require(SecondPROffers.key(Self.tools))
        f.spawn.during = { [appState = f.appState, parent = f.parent] _ in
            if let i = appState.sessions.firstIndex(where: { $0.id == parent.id }) {
                _ = appState.sessions[i].dismissPROffer(key: toolsKey)
            }
            SecondPROffers.withdraw(key: toolsKey, sessionID: parent.id, appState: appState)
        }
        let outcomes = await f.adopter.adopt(offers)
        #expect(f.spawn.requests.map(\.work) == [.pr(url: Self.infra)])
        #expect(outcomes.last == .skipped("no longer offered"))
        #expect(f.retried.offers.map(\.url) == [Self.tools])
    }

    @Test func anOfferAChildAlreadyTookIsNotSpawnedAgain() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        SecondPROffers.withdraw(key: try #require(SecondPROffers.key(Self.infra)), appState: f.appState)
        #expect(await f.adopter.adopt(offer) == .skipped("no longer offered"))
        #expect(f.spawn.requests.isEmpty)
        #expect(f.retried.offers == [offer])
    }

    /// Two polls' batches: the second waits for the first's spawn to end.
    @Test func batchesFromTwoPollsNeverSpawnAtOnce() async throws {
        let f = fixture(offers: [Self.infra, Self.tools])
        let offers = f.appState.prOffers[f.parent.id] ?? []
        f.spawn.holdFirst = true
        f.adopter.enqueue([offers[0]])
        f.adopter.enqueue([offers[1]])
        var turns = 0
        while !f.spawn.isHolding, turns < 1000 {
            await Task.yield()
            turns += 1
        }
        #expect(f.spawn.isHolding)
        for _ in 0..<50 { await Task.yield() }
        #expect(f.spawn.requests.map(\.work) == [.pr(url: Self.infra)])
        f.spawn.release()
        await f.adopter.drain()
        #expect(f.spawn.requests.map(\.work) == [.pr(url: Self.infra), .pr(url: Self.tools)])
    }

    @Test func aRefusalLeavesTheOfferInTheInbox() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        f.spawn.answer = { _ in throw RPCError.applicationError("The SDK runtime is off for work sessions") }
        let outcome = await f.adopter.adopt(offer)
        guard case .refused(let message) = outcome else {
            Issue.record("expected a refusal, got \(outcome)")
            return
        }
        #expect(message.contains("SDK runtime"))
        #expect(f.appState.prOffers[f.parent.id] == [offer])
        #expect(f.notices.sent.isEmpty)
        // A refusal is a try: the card waits for the operator, not the next poll.
        #expect(f.retried.offers.isEmpty)
    }

    /// A refusal that can pass (here a failed `gh` read of the PR) is tried
    /// again on later polls, a few times; then it counts as a refusal.
    @Test func aTemporaryRefusalIsTriedAgainAFewTimes() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        f.spawn.answer = { _ in throw ChildSpawnRefusal("pr_fetch", "Could not read acme/infra#42: timed out") }
        for attempt in 1...SecondPRAutoAdopter.temporaryRetries {
            let outcome = await f.adopter.adopt(offer)
            #expect(outcome == .deferred("Could not read acme/infra#42: timed out"), "attempt \(attempt)")
            #expect(f.retried.offers.count == attempt)
        }
        guard case .refused = await f.adopter.adopt(offer) else {
            Issue.record("expected a refusal once the retries are used up")
            return
        }
        #expect(f.retried.offers.count == SecondPRAutoAdopter.temporaryRetries)
        #expect(f.spawn.requests.count == SecondPRAutoAdopter.temporaryRetries + 1)
    }

    @Test func aRefusalThatWontPassIsNotTriedAgain() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        f.spawn.answer = { _ in throw ChildSpawnRefusal("pr_held", "PR #42 is already infra-work's PR.") }
        guard case .refused = await f.adopter.adopt(offer) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(f.retried.offers.isEmpty)
    }

    @Test func aChildWhoseAgentDidntStartIsNotACleanAdoption() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        f.spawn.answer = { request in
            ["session_id": .string("child"), "agent_started": .bool(false),
             "parent_session_id": .string(request.parentSessionID!.uuidString),
             "warning": .string("The session was created, but its agent didn't start: boom. Start it with: …")]
        }
        #expect(await f.adopter.adopt(offer) == .adopted(childID: "child", agentStarted: false, parentNotice: nil))
    }

    @Test func aTakeoverTellsTheParentsAgentToStopWorkingThere() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        f.spawn.answer = { request in
            ["session_id": .string("child"), "name": .string("infra-pr-42"), "agent_started": .bool(true),
             "parent_session_id": .string(request.parentSessionID!.uuidString), "took_over_worktree": .bool(true),
             "worktree_path": .string("/dev/Corveil/infra-side"), "branch": .string("feature/second"),
             "pr_url": .string(Self.infra), "warning": .string("Stop working there.")]
        }
        #expect(await f.adopter.adopt(offer) == .adopted(childID: "child", agentStarted: true, parentNotice: .sent))
        let notice = try #require(f.notices.sent.first)
        #expect(f.notices.sent.count == 1)
        #expect(notice.sessionID == f.parent.id)
        #expect(notice.key == "childTakeover|child")
        #expect(notice.text.contains("/dev/Corveil/infra-side") && notice.text.contains("infra-pr-42"))
        #expect(notice.text.contains("Stop working there"))

        // An SDK agent that can't take it yet gets it later; one nothing can
        // reach doesn't. The outcome tells the two apart.
        for delivery in [AgentNoticeDelivery.queued, .notSent] {
            f.notices.delivery = delivery
            f.appState.prOffers[f.parent.id] = [offer]
            #expect(await f.adopter.adopt(offer)
                == .adopted(childID: "child", agentStarted: true, parentNotice: delivery))
        }
    }
}
