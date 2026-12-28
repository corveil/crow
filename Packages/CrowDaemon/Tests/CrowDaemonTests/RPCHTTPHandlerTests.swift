import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import NIOCore
import Testing

@testable import CrowDaemon

/// One-shot `POST /rpc` (CROW-1220): Origin, JSON-RPC dispatch, local-only gate.
/// These run `.live`, over loopback: a `.router` test has no peer address, so
/// `WebAuthMiddleware` refuses it before `/rpc` is reached.
@Suite("POST /rpc")
struct RPCHTTPHandlerTests {
    private func tempDevRoot(webPassword: String? = nil) throws -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-rpc-http-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var config = AppConfig()
        if let webPassword { config.webAuth = PasswordHash.make(password: webPassword, iterations: 1000) }
        try ConfigStore.saveConfig(config, devRoot: dir)
        return dir
    }

    private func makeApp(devRoot: String, sessions: SessionStore = SessionStore()) -> some ApplicationProtocol {
        let http = Router(context: CrowHTTPContext.self)
        http.add(middleware: WebAuthMiddleware<CrowHTTPContext>(
            sessions: sessions, devRoot: devRoot, webDir: nil))
        RPCHTTPHandler.mount(
            on: http,
            commandRouter: stubRouter(),
            boundHost: "127.0.0.1",
            devRoot: devRoot)
        return Application(router: http)
    }

    private func stubRouter() -> CommandRouter {
        CommandRouter(handlers: [
            "add-link": { params in
                ["link_id": .string("00000000-0000-0000-0000-000000000001"),
                 "skipped": .bool(false),
                 "echo_url": params["url"] ?? .null]
            },
            "list-sessions": { _ in ["sessions": .array([])] },
        ])
    }

    private func rpcBody(_ method: String, params: [String: JSONValue] = [:]) -> ByteBuffer {
        let request = JSONRPCRequest(id: 1, method: method, params: params.isEmpty ? nil : params)
        let data = (try? JSONEncoder().encode(request)) ?? Data()
        return ByteBuffer(bytes: data)
    }

    private func decode(_ buffer: ByteBuffer) throws -> JSONRPCResponse {
        try JSONDecoder().decode(JSONRPCResponse.self, from: Data(buffer.readableBytesView))
    }

    @Test("a missing Origin round-trips add-link")
    func missingOriginRoundTrips() async throws {
        let devRoot = try tempDevRoot()
        try await makeApp(devRoot: devRoot).test(.live) { client in
            try await client.execute(
                uri: "/rpc", method: .post,
                headers: [.contentType: "application/json"],
                body: rpcBody("add-link", params: [
                    "session_id": .string(UUID().uuidString),
                    "label": .string("PR #1"),
                    "url": .string("https://github.com/corveil/crow/pull/1"),
                    "type": .string("pr"),
                ])
            ) { response in
                #expect(response.status == .ok)
                let body = try decode(response.body)
                #expect(body.error == nil)
                #expect(body.result?["skipped"] == .bool(false))
                #expect(body.result?["echo_url"]?.stringValue
                    == "https://github.com/corveil/crow/pull/1")
            }
        }
    }

    @Test("a cross-site Origin is forbidden")
    func evilOriginIsForbidden() async throws {
        let devRoot = try tempDevRoot()
        try await makeApp(devRoot: devRoot).test(.live) { client in
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            headers[.origin] = "https://evil.example"
            try await client.execute(
                uri: "/rpc", method: .post, headers: headers,
                body: rpcBody("list-sessions")
            ) { response in
                #expect(response.status == .forbidden)
            }
        }
    }

    @Test("a loopback Origin is allowed")
    func loopbackOriginIsAllowed() async throws {
        let devRoot = try tempDevRoot()
        try await makeApp(devRoot: devRoot).test(.live) { client in
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            headers[.origin] = "http://127.0.0.1:8787"
            try await client.execute(
                uri: "/rpc", method: .post, headers: headers,
                body: rpcBody("list-sessions")
            ) { response in
                #expect(response.status == .ok)
                let body = try decode(response.body)
                #expect(body.error == nil)
                #expect(body.result?["sessions"] != nil)
            }
        }
    }

    @Test("malformed JSON is 400")
    func malformedBodyIsBadRequest() async throws {
        let devRoot = try tempDevRoot()
        try await makeApp(devRoot: devRoot).test(.live) { client in
            try await client.execute(
                uri: "/rpc", method: .post,
                headers: [.contentType: "application/json"],
                body: ByteBuffer(string: "not-json")
            ) { response in
                #expect(response.status == .badRequest)
                let body = try decode(response.body)
                #expect(body.error?.code == RPCErrorCode.parseError)
            }
        }
    }

    @Test("local-only methods are refused for a non-local peer")
    func hookEventIsLocalOnly() async throws {
        // A remote user behind a local HTTPS proxy, signed in with the web password:
        // authorized for `/rpc`, but not local-direct.
        let sessions = SessionStore()
        let headers: HTTPFields = [
            .contentType: "application/json",
            .cookie: "crow_session=\(sessions.issue())",
            HTTPField.Name("x-forwarded-for")!: "203.0.113.9",
            HTTPField.Name("x-forwarded-proto")!: "https",
        ]
        let devRoot = try tempDevRoot(webPassword: "pw")
        try await makeApp(devRoot: devRoot, sessions: sessions).test(.live) { client in
            try await client.execute(
                uri: "/rpc", method: .post,
                headers: headers,
                body: rpcBody("hook-event", params: [
                    "event_name": .string("Stop"),
                    "payload": .object([:]),
                ])
            ) { response in
                #expect(response.status == .ok)
                let body = try decode(response.body)
                #expect(body.error?.message == "hook-event is local-only")
            }
        }
    }
}
