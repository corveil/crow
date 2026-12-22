import CrowCore
import CrowEngine
import CrowIPC
import Foundation
import Testing
@testable import CrowDaemon

/// Auto-adopt of second PRs (crow#1833): ``SecondPRAutoAdopter`` with its
/// spawn, config and notifier injected. Nothing here reaches git, GitHub or an
/// agent (ADR 0012); `spawn-child` itself is covered by
/// `ChildSpawnRPCHandlerTests` and CrowEngine's `ChildSpawnRunnerTests`.
@Suite("Second-PR auto-adopt (crow#1833)")
@MainActor
struct SecondPRAutoAdoptTests {
    static let infra = "https://github.com/acme/infra/pull/42"
    static let tools = "https://github.com/acme/tools/pull/7"

    /// What the fake `spawn-child` was asked, and what it answers.
    final class FakeSpawn: @unchecked Sendable {
        var requests: [ChildSpawnRequest] = []
        var answer: (ChildSpawnRequest) throws -> [String: JSONValue] = { request in
            ["session_id": .string("child"), "agent_started": .bool(true),
             "parent_session_id": .string(request.parentSessionID?.uuidString ?? "")]
        }
        /// Runs while a spawn is in flight, as the operator could.
        var during: (@MainActor (ChildSpawnRequest) -> Void)?
    }

    final class Notices: @unchecked Sendable {
        var sent: [(sessionID: UUID, key: String, text: String)] = []
        var delivers = true
    }

    struct Fixture {
        let appState: AppState
        let parent: Session
        let spawn: FakeSpawn
        let notices: Notices
        let adopter: SecondPRAutoAdopter
    }

    private static func config(flag: Bool = true, autoAdopt: Bool = true) -> AppConfig {
        var config = AppConfig()
        if flag { try! ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config) }
        config.threads.children.autoAdopt = autoAdopt
        return config
    }

    private static func offer(_ url: String, to session: Session) -> SessionPROffer {
        let number = Int(url.split(separator: "/").last ?? "") ?? 0
        return SessionPROffer(
            sessionID: session.id, url: url, number: number, repo: "acme/infra", branch: "feature/second",
            reasons: [.worktree], since: Date())
    }

    private func fixture(config: AppConfig = Self.config(), offers: [String] = [Self.infra]) -> Fixture {
        let appState = AppState()
        let parent = Session(name: "app-work", kind: .work)
        appState.sessions = [parent]
        appState.prOffers[parent.id] = offers.map { Self.offer($0, to: parent) }
        let spawn = FakeSpawn()
        let notices = Notices()
        let adopter = SecondPRAutoAdopter(
            appState: appState,
            loadConfig: { config },
            spawn: { request, _ in
                spawn.requests.append(request)
                if let during = spawn.during { await MainActor.run { during(request) } }
                return try spawn.answer(request)
            },
            notifyAgent: { id, key, text in
                notices.sent.append((id, key, text))
                return notices.delivers
            })
        return Fixture(appState: appState, parent: parent, spawn: spawn, notices: notices, adopter: adopter)
    }

    @Test func withTheTrialOffNothingIsSpawned() async {
        let f = fixture(config: Self.config(flag: false))
        let outcomes = await f.adopter.adopt(f.appState.prOffers[f.parent.id] ?? [])
        #expect(outcomes == [.skipped("the threads.children trial is off")])
        #expect(f.spawn.requests.isEmpty)
    }

    @Test func withAutoAdoptOffNothingIsSpawned() async {
        let f = fixture(config: Self.config(autoAdopt: false))
        let outcomes = await f.adopter.adopt(f.appState.prOffers[f.parent.id] ?? [])
        #expect(outcomes == [.skipped("threads.children.autoAdopt is off")])
        #expect(f.spawn.requests.isEmpty)
    }

    @Test func eachOfferIsSpawnedWithItsSessionAsParentAndItsPR() async {
        let f = fixture(offers: [Self.infra, Self.tools])
        let outcomes = await f.adopter.adopt(f.appState.prOffers[f.parent.id] ?? [])
        #expect(f.spawn.requests == [
            ChildSpawnRequest(parentSessionID: f.parent.id, work: .pr(url: Self.infra)),
            ChildSpawnRequest(parentSessionID: f.parent.id, work: .pr(url: Self.tools)),
        ])
        #expect(outcomes == [
            .adopted(childID: "child", agentStarted: true, parentNotified: nil),
            .adopted(childID: "child", agentStarted: true, parentNotified: nil),
        ])
        // No takeover, no notice.
        #expect(f.notices.sent.isEmpty)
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
    }

    @Test func anOfferAChildAlreadyTookIsNotSpawnedAgain() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        SecondPROffers.withdraw(key: try #require(SecondPROffers.key(Self.infra)), appState: f.appState)
        #expect(await f.adopter.adopt(offer) == .skipped("no longer offered"))
        #expect(f.spawn.requests.isEmpty)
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
    }

    @Test func aChildWhoseAgentDidntStartIsNotACleanAdoption() async throws {
        let f = fixture()
        let offer = try #require(f.appState.prOffers[f.parent.id]?.first)
        f.spawn.answer = { request in
            ["session_id": .string("child"), "agent_started": .bool(false),
             "parent_session_id": .string(request.parentSessionID!.uuidString),
             "warning": .string("The session was created, but its agent didn't start: boom. Start it with: …")]
        }
        #expect(await f.adopter.adopt(offer) == .adopted(childID: "child", agentStarted: false, parentNotified: nil))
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
        #expect(await f.adopter.adopt(offer) == .adopted(childID: "child", agentStarted: true, parentNotified: true))
        let notice = try #require(f.notices.sent.first)
        #expect(f.notices.sent.count == 1)
        #expect(notice.sessionID == f.parent.id)
        #expect(notice.key == "childTakeover|child")
        #expect(notice.text.contains("/dev/Corveil/infra-side") && notice.text.contains("infra-pr-42"))
        #expect(notice.text.contains("Stop working there"))

        // An agent that can't take it now: the outcome says so.
        f.notices.delivers = false
        f.appState.prOffers[f.parent.id] = [offer]
        #expect(await f.adopter.adopt(offer) == .adopted(childID: "child", agentStarted: true, parentNotified: false))
    }
}
