import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowIPC
@testable import CrowEngine

/// `pr-offer-list` and `pr-offer-dismiss` (crow#1833): the open second-PR
/// offers, and "Not separate work".
@Suite("pr-offer RPCs (crow#1833)")
@MainActor
struct EnginePROfferRPCTests {
    static let infra = "https://github.com/acme/infra/pull/42"

    private func harness(flagOn: Bool = true) throws -> (CommandRouter, AppState, JSONStore, Session) {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-pr-offer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let appState = AppState()
        let store = JSONStore(directory: tmp)
        let service = SessionService(store: store, appState: appState, hostBridge: NoopHostBridge())
        let session = Session(name: "app-work")
        appState.sessions.append(session)
        store.mutate { $0.sessions.append(session) }
        var config = AppConfig()
        if flagOn { try ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config) }
        let ctx = EngineContext(
            appState: appState, store: store, sessionService: service, issueTracker: nil, telemetryPort: nil,
            devRoot: tmp.path, hostBridge: NoopHostBridge(),
            loadConfig: { [config, path = tmp.path] in (path, config) },
            applyConfig: { _ in nil })
        return (makeEngineRouter(ctx), appState, store, session)
    }

    private func offer(_ session: Session, url: String = infra, since: TimeInterval = 1_000) -> SessionPROffer {
        SessionPROffer(
            sessionID: session.id, url: url, number: 42, repo: "acme/infra", branch: "feature/infra",
            reasons: [.customLink], since: Date(timeIntervalSince1970: since))
    }

    private func call(_ router: CommandRouter, _ method: String, _ params: [String: JSONValue]) async -> JSONRPCResponse {
        await router.handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    @Test func listGivesEachOpenOfferWithItsSession() async throws {
        let (router, appState, _, session) = try harness()
        let other = Session(name: "docs-work")
        appState.sessions.append(other)
        appState.prOffers = [
            session.id: [offer(session, since: 2_000)],
            other.id: [offer(other, url: "https://github.com/acme/docs/pull/7", since: 1_000)],
        ]
        let all = await call(router, "pr-offer-list", [:])
        #expect(all.error == nil)
        #expect(all.result?["flag_on"] == .bool(true))
        guard case .array(let rows)? = all.result?["offers"] else { Issue.record("no offers array"); return }
        #expect(rows.map { $0.objectValue?["url"]?.stringValue } == ["https://github.com/acme/docs/pull/7", Self.infra])
        #expect(rows.last?.objectValue?["session_id"] == .string(session.id.uuidString))
        #expect(rows.last?.objectValue?["session_name"] == .string("app-work"))
        #expect(rows.last?.objectValue?["number"] == .int(42))
        #expect(rows.last?.objectValue?["reasons"] == .array([.string("custom_link")]))

        let one = await call(router, "pr-offer-list", ["session_id": .string(session.id.uuidString)])
        guard case .array(let mine)? = one.result?["offers"] else { Issue.record("no offers array"); return }
        #expect(mine.map { $0.objectValue?["url"]?.stringValue } == [Self.infra])
    }

    /// Offers left over from before the trial went off (the next poll drops
    /// them) aren't listed: with the trial off there are none.
    @Test func listSaysWhenTheTrialIsOff() async throws {
        let (router, appState, _, session) = try harness(flagOn: false)
        appState.prOffers = [session.id: [offer(session)]]
        let response = await call(router, "pr-offer-list", [:])
        #expect(response.result?["flag_on"] == .bool(false))
        #expect(response.result?["offers"] == .array([]))
    }

    @Test func turningTheTrialOffDropsTheOffersAtOnce() throws {
        let appState = AppState()
        let session = Session(name: "app-work")
        appState.prOffers = [session.id: [offer(session)]]
        var on = AppConfig()
        try ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &on)
        SecondPROffers.dropUnlessTrialOn(on, appState: appState)
        #expect(appState.prOffers[session.id]?.count == 1)
        SecondPROffers.dropUnlessTrialOn(AppConfig(), appState: appState)
        #expect(appState.prOffers.isEmpty)
    }

    @Test func listRefusesABadOrUnknownSession() async throws {
        let (router, _, _, _) = try harness()
        #expect(await call(router, "pr-offer-list", ["session_id": .string("nope")]).error != nil)
        #expect(await call(router, "pr-offer-list", ["session_id": .string(UUID().uuidString)]).error != nil)
    }

    @Test func dismissRecordsThePRAndDropsItsOffer() async throws {
        let (router, appState, store, session) = try harness()
        appState.prOffers = [session.id: [offer(session)]]
        let response = await call(router, "pr-offer-dismiss", [
            "session_id": .string(session.id.uuidString),
            "url": .string("https://github.com/ACME/infra/pull/42/files"),
        ])
        #expect(response.error == nil)
        #expect(response.result?["dismissed"] == .bool(true))
        #expect(response.result?["already_dismissed"] == .bool(false))
        #expect(response.result?["withdrawn"] == .int(1))
        #expect(appState.prOffers.isEmpty)
        #expect(appState.sessions.first?.prOfferDismissals == ["acme/infra#42"])
        #expect(store.data.sessions.first(where: { $0.id == session.id })?.prOfferDismissals == ["acme/infra#42"])

        let again = await call(router, "pr-offer-dismiss", [
            "session_id": .string(session.id.uuidString), "url": .string(Self.infra),
        ])
        #expect(again.result?["already_dismissed"] == .bool(true))
        #expect(appState.sessions.first?.prOfferDismissals == ["acme/infra#42"])
    }

    @Test func dismissWorksWithTheTrialOff() async throws {
        let (router, appState, _, session) = try harness(flagOn: false)
        let response = await call(router, "pr-offer-dismiss", [
            "session_id": .string(session.id.uuidString), "url": .string(Self.infra),
        ])
        #expect(response.error == nil)
        #expect(appState.sessions.first?.prOfferDismissals == ["acme/infra#42"])
    }

    @Test func dismissRefusesWhatIsntAPullRequestOrASession() async throws {
        let (router, _, _, session) = try harness()
        let notPR = await call(router, "pr-offer-dismiss", [
            "session_id": .string(session.id.uuidString), "url": .string("https://github.com/acme/infra/issues/42"),
        ])
        #expect(notPR.error != nil)
        let noURL = await call(router, "pr-offer-dismiss", ["session_id": .string(session.id.uuidString)])
        #expect(noURL.error != nil)
        let noSession = await call(router, "pr-offer-dismiss", [
            "session_id": .string(UUID().uuidString), "url": .string(Self.infra),
        ])
        #expect(noSession.error?.message == "Session not found")
    }
}
