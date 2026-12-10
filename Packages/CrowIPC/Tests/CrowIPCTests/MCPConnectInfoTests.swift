import CrowCore
import Foundation
import Testing

@testable import CrowIPC

/// `crow mcp connect` / Settings → Web access (CROW-1705): where an MCP client
/// should connect, and what each case still needs.
@Suite("MCP connect info")
struct MCPConnectInfoTests {

    private func inputs(
        host: String = "127.0.0.1", port: Int = 8787,
        publicURL: String? = nil, seen: String? = nil,
        password: Bool = false, tokens: Int = 0
    ) -> MCPConnectInfo.Inputs {
        MCPConnectInfo.Inputs(
            boundHost: host, port: port, publicURL: publicURL, seenOrigin: seen,
            webPasswordSet: password, activeTokenCount: tokens)
    }

    private func cases(_ payload: [String: JSONValue]) -> [String: [String: JSONValue]] {
        var out: [String: [String: JSONValue]] = [:]
        for value in payload["cases"]?.arrayValue ?? [] {
            guard case .object(let object) = value, let id = object["id"]?.stringValue else { continue }
            out[id] = object
        }
        return out
    }

    private func missing(_ object: [String: JSONValue]?) -> [String] {
        (object?["missing"]?.arrayValue ?? []).compactMap(\.stringValue)
    }

    // MARK: - Base URL order

    @Test("The setting wins over a seen origin")
    func settingWins() {
        let payload = MCPConnectInfo.payload(
            inputs(publicURL: "https://set.example", seen: "https://seen.example"))
        #expect(payload["base"] == .string("https://set.example"))
        #expect(payload["base_source"] == .string("setting"))
        #expect(cases(payload)["remote_token"]?["url"] == .string("https://set.example/mcp"))
        #expect(cases(payload)["claude_connector"]?["url"] == .string("https://set.example/mcp"))
    }

    @Test("A seen origin is used when nothing is set")
    func seenNext() {
        let payload = MCPConnectInfo.payload(inputs(seen: "https://seen.example"))
        #expect(payload["base"] == .string("https://seen.example"))
        #expect(payload["base_source"] == .string("seen"))
        #expect(cases(payload)["remote_token"]?["url"] == .string("https://seen.example/mcp"))
    }

    @Test("A placeholder stands in when there is neither")
    func placeholderLast() {
        let payload = MCPConnectInfo.payload(inputs())
        #expect(payload["base"] == .string(MCPConnectInfo.placeholderBase))
        #expect(payload["base_source"] == .string("placeholder"))
        #expect(payload["public_url"] == .null)
        #expect(payload["seen_origin"] == .null)
        #expect(cases(payload)["remote_token"]?["url"] == .string("<your-public-url>/mcp"))
    }

    // MARK: - Local cases

    @Test("local_http reports the port crowd actually bound")
    func localHTTPUsesPort() {
        let payload = MCPConnectInfo.payload(inputs(port: 9123))
        #expect(cases(payload)["local_http"]?["url"] == .string("http://127.0.0.1:9123/mcp"))
        #expect(payload["http"] == .object(["host": .string("127.0.0.1"), "port": .int(9123)]))
    }

    @Test("A wildcard bind is reached at loopback, a specific address as itself")
    func localHost() {
        #expect(MCPConnectInfo.localHost(boundHost: "0.0.0.0") == "127.0.0.1")
        #expect(MCPConnectInfo.localHost(boundHost: "::") == "127.0.0.1")
        #expect(MCPConnectInfo.localHost(boundHost: "127.0.0.1") == "127.0.0.1")
        #expect(MCPConnectInfo.localHost(boundHost: "100.64.0.7") == "100.64.0.7")
        #expect(MCPConnectInfo.localHost(boundHost: "::1") == "[::1]")
    }

    @Test("local_stdio is ready with no setup")
    func stdioReady() {
        let stdio = cases(MCPConnectInfo.payload(inputs()))["local_stdio"]
        #expect(stdio?["ready"] == .bool(true))
        #expect(missing(stdio).isEmpty)
        #expect(stdio?["claude_add"] == .string("claude mcp add crow -- crow mcp serve"))
        #expect(stdio?["snippet"]?.stringValue?.contains(#""args": ["mcp", "serve"]"#) == true)
        #expect(stdio?["prompt"]?.stringValue?.contains("claude mcp add crow -- crow mcp serve") == true)
    }

    @Test("The cases come in a fixed order")
    func order() {
        let ids = (MCPConnectInfo.payload(inputs())["cases"]?.arrayValue ?? []).compactMap {
            value -> String? in
            if case .object(let object) = value { return object["id"]?.stringValue }
            return nil
        }
        #expect(ids == ["local_stdio", "local_http", "remote_token", "claude_connector"])
    }

    // MARK: - ready / missing

    @Test("With nothing configured, every networked case says what it lacks")
    func nothingConfigured() {
        let all = cases(MCPConnectInfo.payload(inputs()))
        #expect(missing(all["local_http"]) == ["token"])
        #expect(missing(all["remote_token"]) == ["public_url", "token"])
        #expect(missing(all["claude_connector"]) == ["web_password", "public_url"])
        for id in ["local_http", "remote_token", "claude_connector"] {
            #expect(all[id]?["ready"] == .bool(false), "\(id)")
        }
    }

    @Test("A token, a public URL and a web password make every case ready")
    func everythingConfigured() {
        let all = cases(MCPConnectInfo.payload(
            inputs(publicURL: "https://crow.example", password: true, tokens: 2)))
        for (id, object) in all {
            #expect(object["ready"] == .bool(true), "\(id)")
            #expect(missing(object).isEmpty, "\(id)")
        }
    }

    @Test("A seen origin counts as a known base")
    func seenIsKnown() {
        let all = cases(MCPConnectInfo.payload(inputs(seen: "https://seen.example", tokens: 1)))
        #expect(all["remote_token"]?["ready"] == .bool(true))
    }

    @Test("The connector needs an https base: a plain-http seen origin is not one")
    func connectorNeedsHTTPS() {
        let all = cases(MCPConnectInfo.payload(
            inputs(seen: "http://lan.example", password: true, tokens: 1)))
        #expect(missing(all["claude_connector"]) == ["public_url"])
        #expect(all["remote_token"]?["ready"] == .bool(true))
    }

    @Test("The connector needs no token, and the token cases need no password")
    func independentRequirements() {
        let all = cases(MCPConnectInfo.payload(inputs(publicURL: "https://crow.example", password: true)))
        #expect(all["claude_connector"]?["ready"] == .bool(true))
        #expect(missing(all["remote_token"]) == ["token"])
    }

    // MARK: - Tokens

    @Test("Only minted, unexpired tokens count")
    func activeTokens() {
        let now = Date()
        func token(expires: Date?, grant: UUID? = nil) -> MCPTokenRecord {
            MCPTokenRecord(
                id: UUID(), name: "t", prefix: "abcd1234", hashB64: "h", scopes: [.boardRead],
                createdAt: now, expiresAt: expires, grantID: grant)
        }
        let tokens = [
            token(expires: nil),
            token(expires: now.addingTimeInterval(3600)),
            token(expires: now.addingTimeInterval(-1)),
            token(expires: now.addingTimeInterval(3600), grant: UUID()),
        ]
        #expect(MCPConnectInfo.activeTokenCount(tokens, now: now) == 2)
    }

    @Test("Filling a token drops the placeholder note and substitutes everywhere")
    func fillToken() throws {
        let remote = try #require(cases(MCPConnectInfo.payload(inputs(tokens: 1)))["local_http"])
        let prompt = try #require(remote["prompt"]?.stringValue)
        #expect(prompt.contains(MCPConnectInfo.tokenNote))
        let filled = MCPConnectInfo.fillToken(prompt, token: "crow_mcp_SECRET")
        #expect(!filled.contains("<token>"))
        #expect(!filled.contains("is a placeholder"))
        #expect(filled.contains("Authorization: Bearer crow_mcp_SECRET"))
    }

    // MARK: - Seen origin

    @Test("A loopback proxy's X-Forwarded-Host is recorded")
    func recordsLoopbackProxy() {
        let seen = MCPSeenOrigin()
        #expect(seen.current == nil)
        seen.record(forwardedHost: "crow.example.ts.net", forwardedProto: "https", peerIsLoopback: true)
        #expect(seen.current == "https://crow.example.ts.net")
    }

    @Test("A non-loopback peer's X-Forwarded-Host is never recorded")
    func ignoresDirectPeer() {
        let seen = MCPSeenOrigin()
        seen.record(forwardedHost: "evil.example", forwardedProto: "https", peerIsLoopback: false)
        #expect(seen.current == nil)
        seen.record(forwardedHost: "crow.example.ts.net", forwardedProto: "https", peerIsLoopback: true)
        seen.record(forwardedHost: "evil.example", forwardedProto: "https", peerIsLoopback: false)
        #expect(seen.current == "https://crow.example.ts.net")
    }

    @Test("A loopback request with no X-Forwarded-Host records nothing")
    func ignoresDirectLoopback() {
        let seen = MCPSeenOrigin()
        seen.record(forwardedHost: nil, forwardedProto: "https", peerIsLoopback: true)
        seen.record(forwardedHost: "  ", forwardedProto: "https", peerIsLoopback: true)
        #expect(seen.current == nil)
    }

    @Test("The default port is dropped and a proto-less proxy reads as http")
    func originShape() {
        #expect(MCPSeenOrigin.trustedOrigin(
            forwardedHost: "crow.example:443", forwardedProto: "https", peerIsLoopback: true)?.origin
            == "https://crow.example")
        #expect(MCPSeenOrigin.trustedOrigin(
            forwardedHost: "crow.example:8443", forwardedProto: "https", peerIsLoopback: true)?.origin
            == "https://crow.example:8443")
        #expect(MCPSeenOrigin.trustedOrigin(
            forwardedHost: "crow.example", forwardedProto: nil, peerIsLoopback: true)?.origin
            == "http://crow.example")
    }
}
