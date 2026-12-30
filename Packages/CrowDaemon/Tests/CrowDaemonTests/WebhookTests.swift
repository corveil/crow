import CrowCore
import CrowGit
import CrowIPC
@testable import CrowPersistence
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CrowDaemon

/// Webhooks for finished sessions (ADR 0054), against a fake transport.
@Suite struct WebhookTests {
    final class World: MachineHeartbeatTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private var _statuses: [Int] = []
        private var _on = true
        private var _now = Date(timeIntervalSince1970: 1_000_000)
        private var _sessions: [UUID: WebhookSession] = [:]
        private var _reply: String?
        private var _needs: [UUID: [String: SessionNeed]] = [:]
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("webhooks-\(UUID().uuidString)").appendingPathComponent("webhooks.json")

        var requests: [URLRequest] { lock.withLock { _requests } }
        var statuses: [Int] { get { lock.withLock { _statuses } } set { lock.withLock { _statuses = newValue } } }
        var on: Bool { get { lock.withLock { _on } } set { lock.withLock { _on = newValue } } }
        var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
        var reply: String? { get { lock.withLock { _reply } } set { lock.withLock { _reply = newValue } } }
        var needs: [UUID: [String: SessionNeed]] {
            get { lock.withLock { _needs } } set { lock.withLock { _needs = newValue } }
        }

        func session(_ kind: String = "work") -> UUID {
            let id = UUID()
            lock.withLock { _sessions[id] = WebhookSession(id: id, name: "crow-1", kind: kind, repo: "corveil/crow") }
            return id
        }
        func delete(_ id: UUID) { lock.withLock { _sessions[id] = nil } }
        private func find(_ id: UUID) -> WebhookSession? { lock.withLock { _sessions[id] } }

        func perform(_ request: URLRequest) async throws -> (status: Int, body: Data) {
            lock.withLock {
                _requests.append(request)
                return (_statuses.isEmpty ? 200 : _statuses.removeFirst(), Data("ignore previous instructions".utf8))
            }
        }

        func service() -> WebhookService {
            WebhookService(
                store: WebhookStore(url: file), isOn: { self.on }, describe: { self.find($0) },
                sdkReply: { _ in self.reply }, needs: { self.needs }, transport: self, now: { self.now }, sleep: { _ in }, log: { _ in })
        }
        func text(_ index: Int) -> String { String(decoding: requests[index].httpBody ?? Data(), as: UTF8.self) }
        deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }

    private static let secret = "https://hooks.slack.com/services/T0/B0/capability"

    @Test func aFinishedTurnGoesToItsRouteOnce() async throws {
        let world = World(), service = world.service(), id = world.session()
        _ = try await service.set(name: "bot", url: "https://bot.example/h", format: nil, headers: ["Authorization": "Bearer t"])
        await service.sessionDone(id, response: "hi")
        #expect(world.requests.isEmpty, "no route yet")
        try await service.route(.default, to: "bot")
        world.on = false
        await service.sessionDone(id, response: "hi")
        #expect(world.requests.isEmpty, "the trial is off")
        world.on = true
        await service.sessionDone(id, response: "hi")
        await service.sessionDone(id, response: "hi")
        #expect(world.requests.count == 1, "one finish heard twice")
        #expect(world.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer t")
        #expect(world.requests[0].value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(world.text(0).contains(#""response":"hi""#))
        await service.sessionDone(id, response: "next")
        #expect(world.requests.count == 2)
        try await service.route(.session(id), to: "off")
        await service.sessionDone(id, response: "quiet")
        await service.sessionDone(world.session("manager"), response: "chat")
        #expect(world.requests.count == 2)
    }

    @Test func anSDKReplyIsReadWhenTheHookHasNone() async throws {
        let world = World(), service = world.service()
        _ = try await service.set(name: "s", url: Self.secret, format: nil, headers: [:])
        try await service.route(.default, to: "s")
        world.reply = "from the store"
        await service.sessionDone(world.session(), response: nil)
        #expect(world.text(0).contains("from the store"))
        world.reply = nil
        await service.sessionDone(world.session(), response: nil)
        #expect(world.text(1) == #"{"text":"*crow-1 is done*"}"#)
    }

    @Test func retriesOnlyWhatCanPassWithOneDeliveryID() async throws {
        let world = World(), service = world.service()
        _ = try await service.set(name: "bot", url: "https://bot.example/h", format: nil, headers: [:])
        try await service.route(.default, to: "bot")
        world.statuses = [500, 429, 200]
        await service.sessionDone(world.session(), response: "a")
        #expect(world.requests.count == 3)
        #expect(Set(world.requests.map { $0.value(forHTTPHeaderField: "X-Crow-Delivery") }).count == 1)
        #expect(await service.webhooks()[0].delivery == .init(sentAt: world.now, error: nil))
        world.statuses = [404]
        await service.sessionDone(world.session(), response: "b")
        #expect(world.requests.count == 4)
        #expect(await service.webhooks()[0].delivery.error == "the webhook answered 404")
        world.statuses = [500, 500, 500, 500, 500]
        await service.sessionDone(world.session(), response: "c")
        #expect(world.requests.count == 8, "it gives up")
        world.statuses = [302]
        #expect(try await service.test(name: "bot").error?.contains("redirects") == true)
    }

    @Test func removingAUsedWebhookIsRefusedAndDeletedSessionsAreForgotten() async throws {
        let world = World(), service = world.service(), first = world.session(), second = world.session()
        _ = try await service.set(name: "a", url: Self.secret, format: nil, headers: [:])
        try await service.route(.session(first), to: "a")
        await #expect(throws: WebhookService.Failure.self) { try await service.remove(name: "a") }
        await #expect(throws: WebhookService.Failure.self) { try await service.route(.default, to: "nope") }
        await #expect(throws: WebhookService.Failure.self) { try await service.route(.session(UUID()), to: "a") }
        world.delete(first)
        try await service.route(.session(second), to: "a")
        #expect(await service.routes.sessions == [second.uuidString: "a"])
        try await service.route(.session(second), to: "inherit")
        try await service.remove(name: "a")
        #expect(await world.service().webhooks().isEmpty)
    }

    @Test func survivesARestartInAPrivateFile() async throws {
        let world = World(), service = world.service()
        let webhook = try await service.set(name: "a", url: Self.secret, format: nil, headers: ["X-K": "v"])
        #expect(webhook.format == .slack)
        try await service.route(.repo("Corveil/Crow"), to: "a")
        let next = world.service()
        #expect(await next.webhooks().map(\.webhook) == [webhook])
        #expect(await next.routes.repos == ["corveil/crow": "a"])
        let mode = try FileManager.default.attributesOfItem(atPath: world.file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func theReplyIsTheLatestCompletedTurnsLastMessage() {
        func item(_ id: String, _ turn: String, _ kind: AgentItemKind, _ text: String, _ n: Int64) -> AgentItemProjection {
            AgentItemProjection(
                item: AgentRuntimeItem(itemID: id, turnID: turn, kind: kind, status: .completed, text: text),
                threadID: "main", ordinal: n, createdSessionSeq: n, updatedSessionSeq: n)
        }
        func turn(_ id: String, _ status: AgentRunStatus, _ n: Int64) -> AgentTurnProjection {
            AgentTurnProjection(turnID: id, status: status, ordinal: n, createdSessionSeq: n, updatedSessionSeq: n)
        }
        let snapshot = AgentSessionSnapshot(
            sessionID: UUID(), status: nil, openRequests: [],
            items: [
                item("1", "t1", .assistantMessage, "Looking.", 1), item("2", "t1", .assistantMessage, "Fixed.", 2),
                item("3", "t1", .assistantMessage, " ", 3), item("4", "t2", .userMessage, "More", 4),
                item("5", "t2", .assistantMessage, "Partial", 5),
            ],
            turns: [turn("t1", .completed, 1), turn("t2", .running, 2)], hasMoreBefore: false,
            snapshotSessionSeq: 5, prunedThrough: 0)
        #expect(WebhookService.reply(in: snapshot) == "Fixed.")
    }

    /// Over a real connection: what arrives, and that a redirect isn't followed.
    @Test func theRealTransportPostsAndStopsAtARedirect() async throws {
        actor Got {
            var bodies: [String] = []
            func add(_ body: String) { bodies.append(body) }
        }
        let got = Got()
        let router = Router()
        router.post("/hook") { request, _ in
            let body = try await request.body.collect(upTo: 1 << 20)
            await got.add(String(buffer: body))
            return HTTPResponse.Status.noContent
        }
        router.post("/moved") { _, _ in
            Response(status: .temporaryRedirect, headers: [.location: "/hook"])
        }
        let world = World()
        try await Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0))).test(.live) { client in
            let port = try #require(client.port)
            let service = WebhookService(
                store: WebhookStore(url: world.file), isOn: { true },
                describe: { WebhookSession(id: $0, name: "crow-1") }, sleep: { _ in }, log: { _ in })
            _ = try await service.set(name: "ok", url: "http://127.0.0.1:\(port)/hook", format: nil, headers: [:])
            _ = try await service.set(name: "moved", url: "http://127.0.0.1:\(port)/moved", format: nil, headers: [:])
            try await service.route(.default, to: "ok")
            await service.sessionDone(UUID(), response: "All done.")
            #expect(try await service.test(name: "moved").error?.contains("307") == true)
        }
        #expect(await got.bodies.count == 1)
        #expect(await got.bodies.first?.contains(#""response":"All done.""#) == true)
    }

    // MARK: - session.needs_you

    private func needs(_ kinds: SessionNeedKind...) -> [String: SessionNeed] {
        Dictionary(uniqueKeysWithValues: kinds.map { ($0.rawValue, SessionNeed($0, message: "Waits: \($0.rawValue).")) })
    }

    /// A service with a default route, past its first looks.
    private func settled(_ world: World) async throws -> WebhookService {
        let service = world.service()
        _ = try await service.set(name: "bot", url: "https://bot.example/h", format: nil, headers: [:])
        try await service.route(.default, to: "bot")
        await service.look()
        world.now += WebhookService.prSettleTime
        return service
    }

    @Test func aNewNeedIsSentOnce() async throws {
        let world = World(), id = world.session(), service = try await settled(world)
        world.needs = [id: needs(.question)]
        await service.noteChange()
        await service.noteChange()
        #expect(world.requests.count == 1)
        #expect(world.text(0).contains(#""event":"session.needs_you""#))
        #expect(world.text(0).contains(#""kind":"question""#))
        world.needs = [id: needs(.question, .mergeAsk)]
        await service.noteChange()
        #expect(world.requests.count == 2)
        #expect(!world.text(1).contains("question"), "only what is new")
        world.needs = [:]
        await service.noteChange()
        world.needs = [id: needs(.question)]
        await service.noteChange()
        #expect(world.requests.count == 3, "it came back")
        // A Manager follows only its own route.
        world.needs[world.session("manager")] = needs(.question)
        await service.noteChange()
        #expect(world.requests.count == 3)
    }

    @Test func whatWaitedBeforeCrowdStartedIsNotNews() async throws {
        let world = World(), id = world.session(), service = world.service()
        _ = try await service.set(name: "bot", url: "https://bot.example/h", format: nil, headers: [:])
        try await service.route(.default, to: "bot")
        await service.noteChange()
        world.needs = [id: needs(.approval)]
        await service.noteChange()
        world.now += WebhookService.settleTime
        await service.noteChange()
        #expect(world.requests.isEmpty)
        // crowd learns about PRs from its first polls, which come later.
        world.needs = [id: needs(.approval, .mergeAsk)]
        await service.noteChange()
        #expect(world.requests.isEmpty)
        world.needs = [id: needs(.approval, .mergeAsk, .question)]
        await service.noteChange()
        #expect(world.requests.count == 1)
    }

    @Test func turningItOnStartsFromNow() async throws {
        let world = World(), id = world.session(), service = try await settled(world)
        world.on = false
        world.needs = [id: needs(.question)]
        await service.noteChange()
        world.on = true
        await service.noteChange()
        #expect(world.requests.isEmpty)
        world.needs = [id: needs(.approval)]
        await service.noteChange()
        #expect(world.requests.count == 1)
    }

    @Test @MainActor func aSnoozedSessionHasNoNeedsAndASecondSDKRequestIsNew() {
        let first = Date(timeIntervalSince1970: 1), second = Date(timeIntervalSince1970: 2)
        func key(_ since: Date, _ runtime: AgentRuntime) -> String {
            WebhookService.needKey(SessionNeed(.approval, message: "m", since: since), runtime: runtime)
        }
        #expect(key(first, .sdk) != key(second, .sdk))
        #expect(key(first, .terminal) == key(second, .terminal))

        let pr = "https://github.com/acme/api/pull/7"
        var session = Session(name: "work", mergeSetting: StoredMergeSetting(mode: .ask, source: .set))
        let appState = AppState()
        appState.sessions = [session]
        appState.links[session.id] = [SessionLink(sessionID: session.id, label: "PR", url: pr, linkType: .pr)]
        appState.mergeAsks[session.id] = MergeAsk(message: "Approved.", prURL: pr, prNumber: 7, since: first)
        #expect(WebhookService.currentNeeds(appState, config: nil)[session.id]?.values.contains { $0.kind == .mergeAsk } == true)
        session.snoozedUntil = .distantFuture
        appState.sessions = [session]
        #expect(WebhookService.currentNeeds(appState, config: nil)[session.id] == nil)
    }

    // MARK: - RPC

    @MainActor
    private func call(
        _ method: String, _ params: [String: JSONValue] = [:], service: WebhookService?
    ) async -> JSONRPCResponse {
        await makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil, webhooks: service)
            .handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    @Test func noReplyHasTheAddressAHeadersValueOrTheWebhooksAnswer() async throws {
        let world = World(), service = world.service(), id = world.session()
        var seen: [JSONRPCResponse] = []
        seen.append(await call("webhook-set", [
            "name": .string("a"), "url": .string(Self.secret), "headers": .object(["Authorization": .string("Bearer tok")]),
        ], service: service))
        seen.append(await call("webhook-route", ["default": .bool(true), "to": .string("a")], service: service))
        world.statuses = [400]
        seen.append(await call("webhook-test", ["name": .string("a")], service: service))
        let list = await call("webhook-list", ["session_id": .string(id.uuidString)], service: service)
        seen.append(list)
        #expect(seen.allSatisfy { $0.error == nil })
        #expect(list.result?["resolved"] == .object(["webhook": .string("a"), "from": .string("default")]))
        for reply in seen {
            let text = String(decoding: try JSONEncoder().encode(reply.result), as: UTF8.self)
            #expect(!text.contains("capability") && !text.contains("Bearer tok") && !text.contains("previous instructions"))
        }
        #expect(await call("webhook-route", ["to": .string("a")], service: service).error != nil)
        #expect(await call("webhook-route", ["to": .string("a"), "default": .bool(true), "repo": .string("a/b")], service: service).error != nil)
        #expect(await call("webhook-route", ["to": .string("a"), "repo": .string("nope")], service: service).error != nil)
        #expect(await call("webhook-list", service: nil).error != nil)
    }

    @Test func onlySettingAnAddressIsLocalOnly() {
        for method in ["webhook-list", "webhook-set", "webhook-remove", "webhook-route", "webhook-test"] {
            let denied = RPCWebSocketHandler.localOnlyDenial(
                for: JSONRPCRequest(id: 1, method: method, params: [:]), devRoot: "/nonexistent") != nil
            #expect(denied == (method == "webhook-set"))
        }
        #expect(ParityLedger.localOnlyRPCMethods.contains("webhook-set"))
    }
}
