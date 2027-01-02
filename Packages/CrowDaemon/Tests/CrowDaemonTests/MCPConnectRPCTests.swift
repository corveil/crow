import Foundation
import Testing
import CrowCore
import CrowGit
import CrowIPC
import CrowPersistence
import CrowEngine
@testable import CrowDaemon

/// CROW-1705: `mcp-connect-get` and `mcp-public-url-set`, behind `crow mcp
/// connect` and `crow mcp public-url`, plus `set-config`'s validation of the
/// same field — against a temp dev root, never the user's.
@Suite struct MCPConnectRPCTests {
    private func tempDevRoot() -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-mcp-connect-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func call(
        _ method: String, _ params: [String: JSONValue] = [:], devRoot: String,
        port: Int = 8787, seen: MCPSeenOrigin = MCPSeenOrigin()
    ) async -> JSONRPCResponse {
        await makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil, httpHost: "127.0.0.1", httpPort: port, seenOrigin: seen)
            .handle(request: JSONRPCRequest(id: 1, method: method, params: params))
    }

    private func caseObject(_ resp: JSONRPCResponse, _ id: String) -> [String: JSONValue]? {
        (resp.result?["cases"]?.arrayValue ?? [])
            .compactMap(\.objectValue)
            .first { $0["id"]?.stringValue == id }
    }

    @Test @MainActor func connectReportsTheBoundPortAndAPlaceholder() async {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let resp = await call("mcp-connect-get", devRoot: devRoot, port: 9123)
        #expect(resp.error == nil, "\(String(describing: resp.error))")
        #expect(caseObject(resp, "local_http")?["url"] == .string("http://127.0.0.1:9123/mcp"))
        #expect(caseObject(resp, "local_stdio")?["ready"] == .bool(true))
        #expect(resp.result?["base_source"] == .string("placeholder"))
        #expect(resp.result?["active_tokens"] == .int(0))
        #expect(resp.result?["web_password_set"] == .bool(false))
    }

    @Test @MainActor func connectUsesASeenOriginThenTheSetting() async {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let seen = MCPSeenOrigin()
        seen.record(forwardedHost: "seen.example", forwardedProto: "https", peerIsLoopback: true)

        var resp = await call("mcp-connect-get", devRoot: devRoot, seen: seen)
        #expect(resp.result?["base_source"] == .string("seen"))
        #expect(caseObject(resp, "remote_token")?["url"] == .string("https://seen.example/mcp"))

        let set = await call("mcp-public-url-set", ["url": .string("HTTPS://Set.Example/")], devRoot: devRoot)
        #expect(set.result?["public_url"] == .string("https://set.example"))
        #expect(ConfigStore.loadConfig(devRoot: devRoot)?.publicURL == "https://set.example")

        resp = await call("mcp-connect-get", devRoot: devRoot, seen: seen)
        #expect(resp.result?["base_source"] == .string("setting"))
        #expect(caseObject(resp, "remote_token")?["url"] == .string("https://set.example/mcp"))

        let cleared = await call("mcp-public-url-set", ["clear": .bool(true)], devRoot: devRoot)
        #expect(cleared.result?["public_url"] == .null)
        #expect(ConfigStore.loadConfig(devRoot: devRoot)?.publicURL == nil)
    }

    /// The Tailscale switch's address (ADR 0056) comes after both, and isn't
    /// one Claude's servers can reach.
    @Test func connectUsesTheTailscaleAddressLast() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        try ConfigStore.saveConfig(
            AppConfig(webAuth: PasswordHash.make(password: "pw", iterations: 1)), devRoot: devRoot)
        let seen = MCPSeenOrigin()
        let handlers = makeMCPConnectHandlers(
            devRoot: devRoot, httpHost: "127.0.0.1", httpPort: 8787, seenOrigin: seen,
            tailscaleURL: { "https://laptop.example.ts.net" })
        let router = CommandRouter(handlers: handlers)
        var resp = await router.handle(request: JSONRPCRequest(id: 1, method: "mcp-connect-get", params: [:]))
        #expect(resp.result?["base_source"] == .string("tailscale"))
        #expect(caseObject(resp, "remote_token")?["url"] == .string("https://laptop.example.ts.net/mcp"))
        #expect(caseObject(resp, "claude_connector")?["missing"] == .array([.string("public_url")]))

        seen.record(forwardedHost: "seen.example", forwardedProto: "https", peerIsLoopback: true)
        resp = await router.handle(request: JSONRPCRequest(id: 1, method: "mcp-connect-get", params: [:]))
        #expect(resp.result?["base_source"] == .string("seen"))
    }

    @Test @MainActor func publicURLSetRefusesBadInput() async {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let http = await call("mcp-public-url-set", ["url": .string("http://crow.example")], devRoot: devRoot)
        #expect(http.error?.message.contains("https") == true)
        let path = await call("mcp-public-url-set", ["url": .string("https://crow.example/mcp")], devRoot: devRoot)
        #expect(path.error != nil)
        let neither = await call("mcp-public-url-set", devRoot: devRoot)
        #expect(neither.error != nil)
        let both = await call(
            "mcp-public-url-set", ["url": .string("https://a.example"), "clear": .bool(true)], devRoot: devRoot)
        #expect(both.error != nil)
        #expect(ConfigStore.loadConfig(devRoot: devRoot)?.publicURL == nil)
    }

    @Test @MainActor func setConfigValidatesPublicURL() async throws {
        let devRoot = tempDevRoot()
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        var config = AppConfig()
        config.publicURL = "http://crow.example"
        let bad = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        let refused = await call("set-config", ["config": .string(bad)], devRoot: devRoot)
        #expect(refused.error?.message.contains("publicURL") == true)

        config.publicURL = "https://Crow.Example/"
        let good = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        let saved = await call("set-config", ["config": .string(good)], devRoot: devRoot)
        #expect(saved.error == nil, "\(String(describing: saved.error))")
        #expect(ConfigStore.loadConfig(devRoot: devRoot)?.publicURL == "https://crow.example")
    }
}
