import CrowCore
import CrowIPC
import CrowPersistence
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import NIOCore
import Testing

@testable import CrowDaemon

/// Remote web access is off until a web password is set. `WebAuthGuardTests` covers
/// the decision; these drive the production middleware and WebSocket routes over a
/// real loopback server. An `X-Forwarded-For` makes the test client what a local
/// HTTPS proxy is to crowd: a loopback peer carrying a remote user.
@Suite("Remote access off without a web password", .timeLimit(.minutes(1)))
struct RemoteAccessOffTests {
    private func tempDevRoot(webPassword: String? = nil) throws -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-remote-off-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var config = AppConfig()
        // The stored record only has to exist here, so keep the hash cheap.
        if let webPassword { config.webAuth = PasswordHash.make(password: webPassword, iterations: 1000) }
        try ConfigStore.saveConfig(config, devRoot: dir)
        return dir
    }

    /// The HTTP and WebSocket routers as `CrowDaemon.run` pairs them.
    private func makeApp(devRoot: String, sessions: SessionStore = SessionStore()) -> some ApplicationProtocol {
        let commandRouter = CommandRouter(handlers: ["ping": { @Sendable _ in ["pong": .bool(true)] }])

        let http = Router(context: CrowHTTPContext.self)
        WebAuthRoutes.mount(
            on: http, sessions: sessions, loginLimiter: LoginRateLimiter(), devRoot: devRoot, webDir: nil)
        RPCHTTPHandler.mount(on: http, commandRouter: commandRouter, boundHost: "127.0.0.1", devRoot: devRoot)
        StaticAssets.mount(on: http)

        let ws = Router(context: CrowWSContext.self)
        RPCWebSocketHandler.mount(
            on: ws, commandRouter: commandRouter, eventHub: EventHub(), agentEvents: AgentEventHub(store: nil),
            boundHost: "127.0.0.1", sessions: sessions, devRoot: devRoot)
        // The stub cockpit runs no tmux server; a refused upgrade never touches it.
        TerminalWebSocket.mount(
            on: ws, cockpit: TerminalCockpit(previewCapture: { _ in nil }),
            boundHost: "127.0.0.1", sessions: sessions, devRoot: devRoot)

        return Application(
            router: http,
            server: .http1WebSocketUpgrade(webSocketRouter: ws),
            configuration: .init(address: .hostname("127.0.0.1", port: 0), serverName: "crowd-test"))
    }

    private static let proxied: HTTPFields = [
        HTTPField.Name("x-forwarded-for")!: "203.0.113.9",
        HTTPField.Name("x-forwarded-proto")!: "https",
    ]
    private static func proxied(accept: String) -> HTTPFields {
        var fields = proxied
        fields[.accept] = accept
        return fields
    }
    private static let html = "text/html,application/xhtml+xml"
    private static let ping = ByteBuffer(string: #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{}}"#)

    // MARK: - HTTP, no password

    @Test("A remote page load gets the 403 page, at any path and at /login")
    func pageLoadGetsTheOffPage() async throws {
        let headers = Self.proxied(accept: Self.html)
        try await makeApp(devRoot: try tempDevRoot()).test(.live) { client in
            for path in ["/", "/index.html", "/terminal.html", "/login"] {
                try await client.execute(uri: path, method: .get, headers: headers) { response in
                    let text = String(buffer: response.body)
                    #expect(response.status == .forbidden, "\(path)")
                    #expect(response.headers[.contentType]?.hasPrefix("text/html") == true)
                    #expect(response.headers[.cacheControl] == "no-store")
                    #expect(text.contains("Remote access is off"))
                    #expect(text.contains("This Crow has no web password."))
                    #expect(text.contains("crow web-password set"))
                    // A direct peer stays refused after a password is set, so the
                    // page must not promise that a password is enough.
                    #expect(text.contains("only through an HTTPS proxy on that machine"))
                    #expect(!text.contains("loginForm"), "\(path) must not offer a login that can't work")
                }
            }
        }
    }

    @Test("Any other remote request gets 403 with the JSON body")
    func otherRequestsGetJSON() async throws {
        let headers = Self.proxied(accept: "application/json")
        let pageHeaders = Self.proxied(accept: Self.html)
        let expected = [
            "error": "remote_access_off",
            "message": "Remote access is off: no web password is set. "
                + "Run crow web-password set on the machine that runs crowd, and connect through an HTTPS proxy "
                + "on that machine. Direct connections from other hosts are always refused.",
        ]
        try await makeApp(devRoot: try tempDevRoot()).test(.live) { client in
            func expectOff(_ uri: String, _ method: HTTPRequest.Method, _ headers: HTTPFields, body: ByteBuffer? = nil) async throws {
                try await client.execute(uri: uri, method: method, headers: headers, body: body) { response in
                    #expect(response.status == .forbidden, "\(method) \(uri)")
                    #expect(response.headers[.contentType]?.hasPrefix("application/json") == true)
                    let object = try JSONDecoder().decode([String: String].self, from: Data(response.body.readableBytesView))
                    #expect(object == expected)
                }
            }
            try await expectOff("/auth/check", .get, headers)
            try await expectOff("/app.js", .get, headers)
            try await expectOff("/rpc", .post, headers, body: Self.ping)
            // Accept: text/html doesn't turn a POST into a page load.
            try await expectOff("/rpc", .post, pageHeaders, body: Self.ping)
        }
    }

    @Test("Local-direct requests are served as before")
    func localDirectIsUnchanged() async throws {
        try await makeApp(devRoot: try tempDevRoot()).test(.live) { client in
            try await client.execute(uri: "/auth/check", method: .get) { #expect($0.status == .noContent) }
            try await client.execute(uri: "/", method: .get, headers: [.accept: Self.html]) {
                #expect($0.status == .ok)
            }
            try await client.execute(uri: "/rpc", method: .post, body: Self.ping) { response in
                #expect(response.status == .ok)
                #expect(String(buffer: response.body).contains("pong"))
            }
        }
    }

    // MARK: - HTTP, with a password

    @Test("With a password set, the login page and the bare 401 are unchanged")
    func passwordSetStillServesLogin() async throws {
        let sessions = SessionStore()
        let token = sessions.issue()
        var signedIn = Self.proxied(accept: "application/json")
        signedIn[.cookie] = "crow_session=\(token)"
        let page = Self.proxied(accept: Self.html), fetch = Self.proxied(accept: "application/json")
        let cookie = signedIn
        try await makeApp(devRoot: try tempDevRoot(webPassword: "pw"), sessions: sessions).test(.live) { client in
            for path in ["/", "/login"] {
                try await client.execute(uri: path, method: .get, headers: page) { response in
                    #expect(response.status == .ok, "\(path)")
                    #expect(String(buffer: response.body).contains("loginForm"))
                }
            }
            try await client.execute(uri: "/auth/check", method: .get, headers: fetch) {
                #expect($0.status == .unauthorized)
            }
            try await client.execute(uri: "/auth/check", method: .get, headers: cookie) {
                #expect($0.status == .noContent)
            }
        }
    }

    // MARK: - WebSocket upgrades

    /// The status a WebSocket upgrade request on `path` is answered with: 101 when
    /// the server accepts it, and Hummingbird's bare 400 when a route refuses it.
    ///
    /// Sent with a plain HTTP client, which closes its connection whatever the
    /// answer; `client.ws` throws on a refusal without closing.
    private func upgradeStatus(
        _ path: String, headers: HTTPFields, devRoot: String, sessions: SessionStore
    ) async throws -> HTTPResponse.Status {
        var fields = headers
        fields[.connection] = "Upgrade"
        fields[.upgrade] = "websocket"
        fields[.secWebSocketVersion] = "13"
        fields[.secWebSocketKey] = "dGhlIHNhbXBsZSBub25jZQ=="
        let request = TestClient.Request(path, method: .get, authority: "localhost", headers: fields)
        return try await makeApp(devRoot: devRoot, sessions: sessions).test(.live) { client in
            try await client.finishConnecting()
            let port = try #require(client.port)
            return try await TestClient.withClient(host: "localhost", port: port) {
                try await $0.execute(request).status
            }
        }
    }

    @Test("A proxied WebSocket upgrade is refused with no password", arguments: ["/rpc", "/terminal"])
    func proxiedUpgradeIsRefused(path: String) async throws {
        // A session left from before the password was cleared doesn't help.
        let sessions = SessionStore()
        var headers = Self.proxied
        headers[.cookie] = "crow_session=\(sessions.issue())"
        #expect(try await upgradeStatus(path, headers: Self.proxied, devRoot: tempDevRoot(), sessions: sessions) == .badRequest)
        #expect(try await upgradeStatus(path, headers: headers, devRoot: tempDevRoot(), sessions: sessions) == .badRequest)
    }

    /// The control for the test above: the same request does upgrade once the reason
    /// to refuse it is gone, so a refusal there is the guard's.
    @Test("The /rpc upgrade works local-direct, and proxied with a password and a session")
    func allowedUpgradesStillWork() async throws {
        let sessions = SessionStore()
        var headers = Self.proxied
        headers[.cookie] = "crow_session=\(sessions.issue())"
        let withPassword = try tempDevRoot(webPassword: "pw")
        #expect(try await upgradeStatus("/rpc", headers: [:], devRoot: tempDevRoot(), sessions: sessions) == .switchingProtocols)
        #expect(try await upgradeStatus("/rpc", headers: headers, devRoot: withPassword, sessions: sessions) == .switchingProtocols)
        #expect(try await upgradeStatus("/rpc", headers: Self.proxied, devRoot: withPassword, sessions: sessions) == .badRequest)
    }

    /// ADR 0056: Crow on 8443, and another app on 443 of the same name. A page of
    /// that app has the operator's cookie.
    @Test("A page on another port of Crow's own host can't use the session", arguments: ["/rpc", "/terminal"])
    func anotherPortOfTheHostIsRefused(path: String) async throws {
        let sessions = SessionStore()
        let root = try tempDevRoot(webPassword: "pw")
        var headers = Self.proxied
        headers[.cookie] = "crow_session=\(sessions.issue())"
        headers[HTTPField.Name("x-forwarded-host")!] = "laptop.example.ts.net:8443"
        headers[.origin] = "https://laptop.example.ts.net"
        #expect(try await upgradeStatus(path, headers: headers, devRoot: root, sessions: sessions) == .badRequest)
        guard path == "/rpc" else { return }
        let foreign = headers
        headers[.origin] = "https://laptop.example.ts.net:8443"
        let own = headers
        #expect(try await upgradeStatus(path, headers: own, devRoot: root, sessions: sessions) == .switchingProtocols)
        try await makeApp(devRoot: root, sessions: sessions).test(.live) { client in
            try await client.execute(uri: path, method: .post, headers: foreign, body: Self.ping) { #expect($0.status == .forbidden) }
            try await client.execute(uri: path, method: .post, headers: own, body: Self.ping) { #expect($0.status == .ok) }
        }
    }

    // MARK: - Startup log

    @Test("Startup says remote access is off, and never UNAUTHENTICATED")
    func startupLines() throws {
        var withPassword = AppConfig()
        withPassword.webAuth = PasswordHash.make(password: "pw", iterations: 1000)
        for config in [nil, AppConfig()] {
            let line = CrowDaemon.webAccessStartupLine(config: config)
            #expect(line.contains("remote web access is off"))
            #expect(line.contains("crow web-password set"))
            #expect(line.contains("HTTPS proxy"))
            #expect(line.contains("X-Forwarded-For"))
        }
        #expect(CrowDaemon.webAccessStartupLine(config: withPassword).contains("X-Forwarded-For"))

        #expect(CrowDaemon.webAccessBindWarning(host: "127.0.0.1") == nil)
        let warning = try #require(CrowDaemon.webAccessBindWarning(host: "0.0.0.0"))
        #expect(!warning.contains("UNAUTHENTICATED"))
        #expect(warning.contains("refuse"))
        #expect(warning.contains("HTTPS proxy"))
    }
}
