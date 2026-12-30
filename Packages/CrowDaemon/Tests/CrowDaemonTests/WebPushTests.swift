import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import Crypto
import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CrowDaemon

@Suite struct WebPushTests {
    // MARK: - Crypto

    /// RFC 8291, Appendix A: the whole body, byte for byte.
    @Test func encryptsTheRFCExample() throws {
        let sender = try P256.KeyAgreement.PrivateKey(rawRepresentation: #require(
            WebPushCrypto.decodeBase64URL("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")))
        let salt = try #require(WebPushCrypto.decodeBase64URL("DGv6ra1nlYgDCS1FRnbzlw"))
        let body = try WebPushCrypto.encrypt(
            Data("When I grow up, I want to be a watermelon".utf8),
            p256dh: "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4",
            auth: "BTBZMqHH6r4Tts7J_aSIgg", senderKey: sender, salt: salt)
        #expect(WebPushCrypto.base64URL(body)
            == "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")
    }

    @Test func vapidTokenIsSignedForTheEndpointsOrigin() throws {
        let key = P256.Signing.PrivateKey()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let header = try WebPushCrypto.authorization(
            endpoint: #require(URL(string: "https://web.push.apple.com/secret-path")), key: key, now: now)
        let parts = header.dropFirst("vapid t=".count).components(separatedBy: ", k=")
        let token = try #require(parts.first).split(separator: ".").map(String.init)
        #expect(parts.last == WebPushCrypto.base64URL(key.publicKey.x963Representation))
        let claimData = try #require(WebPushCrypto.decodeBase64URL(token[1]))
        let claims = try #require(JSONSerialization.jsonObject(with: claimData) as? [String: Any])
        #expect(claims["aud"] as? String == "https://web.push.apple.com")
        #expect(claims["exp"] as? Int == 1_800_000_000 + 12 * 3600)
        #expect((claims["sub"] as? String)?.hasPrefix("https://") == true)
        let raw = try #require(WebPushCrypto.decodeBase64URL(token[2]))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        #expect(key.publicKey.isValidSignature(signature, for: Data((token[0] + "." + token[1]).utf8)))
    }

    // MARK: - Service

    private final class World: MachineHeartbeatTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private var _statuses: [Int] = []
        private var _sessions: [UUID: WebPushSessionState] = [:]
        private var _settings = NotificationSettings()
        private var _now = Date(timeIntervalSince1970: 1_800_000_000)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-push-\(UUID().uuidString)/web-push.json")

        var requests: [URLRequest] { lock.withLock { _requests } }
        var statuses: [Int] { get { lock.withLock { _statuses } } set { lock.withLock { _statuses = newValue } } }
        var sessions: [UUID: WebPushSessionState] {
            get { lock.withLock { _sessions } } set { lock.withLock { _sessions = newValue } }
        }
        var settings: NotificationSettings {
            get { lock.withLock { _settings } } set { lock.withLock { _settings = newValue } }
        }
        var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }

        func perform(_ request: URLRequest) async throws -> (status: Int, body: Data) {
            lock.withLock {
                _requests.append(request)
                return (_statuses.isEmpty ? 201 : _statuses.removeFirst(), Data())
            }
        }

        func service() -> WebPushService {
            WebPushService(
                store: WebPushStore(url: file), settings: { self.settings }, snapshot: { self.sessions },
                transport: self, now: { self.now }, sleep: { _ in }, log: { _ in })
        }
        deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }

    private static let auth = "BTBZMqHH6r4Tts7J_aSIgg"

    @discardableResult
    private func add(
        _ service: WebPushService, _ path: String = "a", events: WebPushEvents? = nil, replacing: UUID? = nil
    ) async throws -> WebPushDevice {
        try await service.add(
            endpoint: "https://web.push.apple.com/" + path,
            p256dh: WebPushCrypto.base64URL(P256.KeyAgreement.PrivateKey().publicKey.x963Representation),
            auth: Self.auth, name: "iPhone", events: events, replacing: replacing)
    }

    @Test func sendsAnEncryptedPushAndRecordsIt() async throws {
        let world = World(), service = world.service()
        try await add(service)
        let key = UUID().uuidString
        await service.notify(.agentWaiting, key: key, title: "Agent Waiting — secret-name", body: "b")
        let request = try #require(world.requests.first)
        #expect(request.value(forHTTPHeaderField: "Content-Encoding") == "aes128gcm")
        #expect(request.value(forHTTPHeaderField: "Topic")?.count == 32)
        let headers = (request.allHTTPHeaderFields ?? [:]).values.joined(separator: " ")
        #expect(!headers.contains(key))
        let body = try #require(request.httpBody)
        #expect(body.range(of: Data("secret-name".utf8)) == nil)
        #expect(await service.devices().first?.delivery.sentAt == world.now)
    }

    @Test func settingsScopeAndDedupHoldAPushBack() async throws {
        let world = World(), service = world.service()
        let device = try await add(service)
        await service.notify(.taskComplete, key: "k", title: "t", body: "b")
        #expect(world.requests.isEmpty)
        _ = try await service.set(id: device.id, events: .all)
        await service.notify(.taskComplete, key: "k", title: "t", body: "b")
        await service.notify(.taskComplete, key: "k", title: "t", body: "b")
        #expect(world.requests.count == 1)
        world.now += 3
        world.settings = NotificationSettings(globalMute: true)
        await service.notify(.taskComplete, key: "k", title: "t", body: "b")
        #expect(world.requests.count == 1)
        // A test answers "does it reach this phone", muted or not.
        _ = try await service.test(id: nil)
        #expect(world.requests.count == 2)
    }

    @Test func aGoneSubscriptionIsRemovedAndAFailingOneKept() async throws {
        let world = World(), service = world.service()
        try await add(service)
        world.statuses = [500, 503, 429]
        await service.notify(.agentWaiting, key: "a", title: "t", body: "b")
        #expect(world.requests.count == 3)
        #expect(await service.devices().first?.delivery.error == "the push service answered 429")
        world.statuses = [403]
        await service.notify(.agentWaiting, key: "b", title: "t", body: "b")
        #expect(world.requests.count == 4)
        world.statuses = [410]
        await service.notify(.agentWaiting, key: "c", title: "t", body: "b")
        #expect(await service.devices().isEmpty)
        // Gone on disk too.
        #expect(await world.service().devices().isEmpty)
    }

    @Test func devicesAndKeySurviveARestartInAPrivateFile() async throws {
        let world = World(), service = world.service()
        let key = try await service.publicKey()
        let device = try await add(service, events: .all)
        let next = world.service()
        #expect(try await next.publicKey() == key)
        #expect(await next.devices().map(\.device) == [device])
        let mode = try FileManager.default.attributesOfItem(atPath: world.file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func aNewEndpointKeepsTheDevice() async throws {
        let world = World(), service = world.service()
        let first = try await add(service, "old", events: .all)
        let second = try await add(service, "new", replacing: first.id)
        #expect(second.id == first.id)
        #expect(second.events == .all)
        #expect(await service.devices().count == 1)
        await #expect(throws: WebPushService.Failure.self) {
            try await service.add(
                endpoint: "https://127.0.0.1/x", p256dh: second.p256dh, auth: Self.auth, name: "",
                events: nil, replacing: nil)
        }
        await #expect(throws: WebPushService.Failure.self) {
            try await service.add(
                endpoint: second.endpoint, p256dh: "AAAA", auth: Self.auth, name: "", events: nil, replacing: nil)
        }
    }

    @Test func watchesSessionsOnceSettled() async throws {
        let world = World(), service = world.service()
        try await add(service)
        let id = UUID()
        let idle = WebPushSessionState(name: "crow-1")
        let asking = WebPushSessionState(name: "crow-1", ask: "Use Bash?")
        world.sessions = [id: idle]
        await service.noteChange()
        world.sessions = [id: asking]
        await service.noteChange()
        #expect(world.requests.isEmpty, "still settling after a start")
        world.now += WebPushService.settleTime
        world.sessions = [id: idle]
        await service.noteChange()
        world.sessions = [id: asking, UUID(): asking]
        await service.noteChange()
        #expect(world.requests.count == 1, "a session seen for the first time only sets its baseline")
        await service.noteChange()
        #expect(world.requests.count == 1)
    }

    @Test @MainActor func readsTheStateTheSidebarDraws() {
        let appState = AppState()
        let session = Session(name: "crow-1")
        appState.sessions = [session]
        let hook = appState.hookState(for: session.id)
        func state() -> WebPushSessionState? { WebPushService.sessionStates(appState)[session.id] }
        #expect(state() == WebPushSessionState(name: "crow-1"))
        hook.pendingNotification = HookNotification(message: "waiting", notificationType: "idle_prompt")
        #expect(state()?.ask == nil)
        hook.pendingNotification = HookNotification(message: " Use Bash? ", notificationType: "permission_prompt")
        hook.activityState = .done
        appState.prStatus[session.id] = PRStatus(checksPass: .failing, reviewStatus: .changesRequested)
        #expect(state() == WebPushSessionState(
            name: "crow-1", ask: "Use Bash?", isDone: true, changesRequested: true, checksFailing: true))
    }

    @Test func theHubReportsItsNotifications() async {
        let hub = EventHub()
        await confirmation { heard in
            await hub.observeNotifications { event, key, title, body in
                #expect(event == .autoMergeBlocked)
                #expect([key, title, body] == ["k", "t", "b"])
                heard()
            }
            await hub.broadcastNotification(event: .autoMergeBlocked, key: "k", title: "t", body: "b")
            await hub.broadcast()
        }
    }

    // MARK: - RPC

    @MainActor
    private func call(
        _ method: String, _ params: [String: JSONValue] = [:], service: WebPushService?
    ) async -> JSONRPCResponse {
        await makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil, webPush: service)
            .handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    @Test func rpcsRunADeviceFromOnToOffAndNeverReturnItsAddress() async throws {
        let world = World(), service = world.service()
        let endpoint = "https://web.push.apple.com/capability"
        let p256dh = WebPushCrypto.base64URL(P256.KeyAgreement.PrivateKey().publicKey.x963Representation)
        let added = await call("push-device-add", [
            "endpoint": .string(endpoint), "p256dh": .string(p256dh), "auth": .string(Self.auth),
            "name": .string("iPhone Safari"),
        ], service: service)
        let device = try #require(added.result?["device"]?.objectValue)
        let id = try #require(device["id"])
        #expect(device["events"] == .string("needs_you"))

        let list = await call("push-device-list", ["endpoint": .string(endpoint)], service: service)
        #expect(list.result?["this_device"] == id)
        let text = String(decoding: try JSONEncoder().encode(list.result), as: UTF8.self)
        #expect(!text.contains("capability") && !text.contains(p256dh) && !text.contains(Self.auth))

        #expect(await call("push-device-set", ["id": id, "events": .string("loud")], service: service).error != nil)
        #expect(await call("push-device-set", ["id": id, "events": .string("all")], service: service).error == nil)
        #expect(await call("push-test", ["id": id], service: service).result?["sent"] == .bool(true))
        #expect(await call("push-device-remove", ["id": id], service: service).error == nil)
        #expect(await call("push-device-remove", ["id": id], service: service).error != nil)
        #expect(await call("push-test", service: service).error != nil)
        #expect(await call("push-device-list", service: nil).error != nil)
    }

    /// A phone turns push on over a remote connection.
    @Test func noPushRPCIsLocalOnly() {
        for method in ["push-device-list", "push-device-add", "push-device-set", "push-device-remove", "push-test"] {
            #expect(RPCWebSocketHandler.localOnlyDenial(
                for: JSONRPCRequest(id: 1, method: method, params: [:]), devRoot: "/nonexistent") == nil)
        }
    }
}
