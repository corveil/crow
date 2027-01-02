import CrowCore
import Foundation

/// Where an MCP client should connect to Crow, for `crow mcp connect` and
/// Settings → Web access (CROW-1705).
///
/// The right answer depends on where the client runs, which Crow can't know, so
/// this lists every case with what each needs:
///
/// | `id` | Client | Address |
/// | --- | --- | --- |
/// | `local_stdio` | this machine, can launch a command | `crow mcp serve`, no URL or token |
/// | `local_http` | this machine, HTTP only | `http://127.0.0.1:<port>/mcp` + token |
/// | `remote_token` | another device | `<base>/mcp` + token |
/// | `claude_connector` | Claude web, Desktop, mobile | `<base>/mcp`, OAuth |
///
/// `<base>` is the public origin, taken in order from the `publicURL` setting
/// (`base_source: "setting"`), the last origin seen through a trusted proxy
/// (`"seen"`, see ``MCPSeenOrigin``), the address the Tailscale switch set up
/// and checked (`"tailscale"`, ADR 0056) and a placeholder (`"placeholder"`).
///
/// Pure: no socket, no disk, no clock beyond what the caller counted, so the
/// daemon handler and the tests build the same payload.
public enum MCPConnectInfo {

    /// What the daemon knows when asked.
    public struct Inputs: Sendable, Equatable {
        /// The host `crowd` bound its HTTP listener to (`--host`).
        public var boundHost: String
        /// The port it bound (`--http-port`).
        public var port: Int
        /// ``AppConfig/publicURL``, already normalized.
        public var publicURL: String?
        /// The last origin seen through a trusted proxy, if any.
        public var seenOrigin: String?
        /// The Tailscale switch's address, while it is known to reach crowd.
        public var tailscaleURL: String?
        public var webPasswordSet: Bool
        /// Minted tokens that are not expired. OAuth access tokens don't count:
        /// they belong to a connector and can't be copied into another client.
        public var activeTokenCount: Int

        public init(
            boundHost: String, port: Int, publicURL: String?, seenOrigin: String?,
            tailscaleURL: String? = nil, webPasswordSet: Bool, activeTokenCount: Int
        ) {
            self.boundHost = boundHost
            self.port = port
            self.publicURL = publicURL
            self.seenOrigin = seenOrigin
            self.tailscaleURL = tailscaleURL
            self.webPasswordSet = webPasswordSet
            self.activeTokenCount = activeTokenCount
        }
    }

    /// Stands in for the public origin until one is set or seen.
    public static let placeholderBase = "<your-public-url>"
    /// Stands in for a bearer token. Settings swaps in a freshly minted one.
    public static let tokenPlaceholder = "<token>"
    public static let docsURL = "https://github.com/corveil/crow/blob/main/docs/mcp.md"
    /// The one line of a setup prompt that explains ``tokenPlaceholder``.
    /// ``fillToken(_:token:)`` drops it, since it is false once a token is in.
    static let tokenNote =
        "Note: \(tokenPlaceholder) is a placeholder. Ask me for the token (I mint it with `crow mcp token mint`), and never print it or commit it."

    /// The `missing` values, which name what the operator still has to do.
    public enum Missing: String, Sendable {
        case token
        case publicURL = "public_url"
        case webPassword = "web_password"
    }

    /// Count the minted, unexpired tokens in `tokens`.
    public static func activeTokenCount(_ tokens: [MCPTokenRecord], now: Date = Date()) -> Int {
        tokens.filter { $0.grantID == nil && !$0.isExpired(now: now) }.count
    }

    /// The base for the remote cases, and where it came from.
    public static func base(
        publicURL: String?, seenOrigin: String?, tailscaleURL: String? = nil
    ) -> (base: String, source: String) {
        if let publicURL, !publicURL.isEmpty { return (publicURL, "setting") }
        if let seenOrigin, !seenOrigin.isEmpty { return (seenOrigin, "seen") }
        if let tailscaleURL, !tailscaleURL.isEmpty { return (tailscaleURL, "tailscale") }
        return (placeholderBase, "placeholder")
    }

    /// The host a client on this machine uses for the HTTP endpoint. A wildcard
    /// bind (`0.0.0.0`, `::`) listens on loopback too, so `127.0.0.1` is right;
    /// a specific address is the only one that answers, so it is used as is.
    public static func localHost(boundHost: String) -> String {
        let host = boundHost.trimmingCharacters(in: .whitespaces)
        switch host.lowercased() {
        case "", "0.0.0.0", "::", "[::]", "*": return "127.0.0.1"
        default:
            if host.contains(":") && !host.hasPrefix("[") { return "[\(host)]" }
            return host
        }
    }

    /// Put a real token into a snippet or prompt built with ``tokenPlaceholder``,
    /// dropping the prompt's line that explains the placeholder.
    public static func fillToken(_ text: String, token: String) -> String {
        text.components(separatedBy: "\n")
            .filter { $0 != tokenNote }
            .joined(separator: "\n")
            .replacingOccurrences(of: tokenPlaceholder, with: token)
    }

    // MARK: - Payload

    /// The `mcp-connect-get` result, which `crow mcp connect` prints as is.
    public static func payload(_ inputs: Inputs) -> [String: JSONValue] {
        let (base, baseSource) = base(
            publicURL: inputs.publicURL, seenOrigin: inputs.seenOrigin, tailscaleURL: inputs.tailscaleURL)
        let localURL = "http://\(localHost(boundHost: inputs.boundHost)):\(inputs.port)/mcp"
        let remoteURL = "\(base)/mcp"
        let hasToken = inputs.activeTokenCount > 0
        let baseKnown = baseSource != "placeholder"

        var remoteMissing: [Missing] = []
        if !baseKnown { remoteMissing.append(.publicURL) }
        if !hasToken { remoteMissing.append(.token) }

        // Claude's servers reach the connector URL from the internet over TLS, so
        // an `http` origin seen through a plain-http proxy is no base for it, nor
        // is the Tailscale switch's address, which only the tailnet reaches.
        var connectorMissing: [Missing] = []
        if !inputs.webPasswordSet { connectorMissing.append(.webPassword) }
        if !baseKnown || baseSource == "tailscale" || !base.hasPrefix("https://") { connectorMissing.append(.publicURL) }

        let cases: [JSONValue] = [
            .object(localStdioCase()),
            .object(httpCase(
                id: "local_http", title: "Local client over HTTP",
                summary: "A client on this machine that speaks only HTTP. Every /mcp request needs a bearer token, even from localhost.",
                url: localURL, missing: hasToken ? [] : [.token],
                anchor: "remote-client-http")),
            .object(httpCase(
                id: "remote_token", title: "Remote client with a token",
                summary: "A client on another device, through the HTTPS proxy in front of crowd (Tailscale serve, ngrok, a port forward).",
                url: remoteURL, missing: remoteMissing,
                anchor: "remote-client-http")),
            .object(connectorCase(url: remoteURL, missing: connectorMissing)),
        ]

        return [
            "http": .object([
                "host": .string(inputs.boundHost),
                "port": .int(inputs.port),
            ]),
            "public_url": inputs.publicURL.map(JSONValue.string) ?? .null,
            "seen_origin": inputs.seenOrigin.map(JSONValue.string) ?? .null,
            "web_password_set": .bool(inputs.webPasswordSet),
            "active_tokens": .int(inputs.activeTokenCount),
            "base": .string(base),
            "base_source": .string(baseSource),
            "docs_url": .string(docsURL),
            "cases": .array(cases),
        ]
    }

    // MARK: - Cases

    static func localStdioCase() -> [String: JSONValue] {
        let snippet = """
            {
              "mcpServers": {
                "crow": {
                  "command": "crow",
                  "args": ["mcp", "serve"]
                }
              }
            }
            """
        let claudeAdd = "claude mcp add crow -- crow mcp serve"
        let prompt = """
            Connect this coding agent to Crow's MCP server. Crow runs on this machine, so use the stdio transport: no URL and no token.

            If you are Claude Code, run:
              \(claudeAdd)

            Otherwise, add this server to your MCP client configuration:
            \(snippet)

            `crow mcp serve` serves the read scopes by default. sessions:prompt and sessions:spawn, which reach running agents, and sessions:merge, which can lead to a merge, are served only when named with --scope.

            Reload your MCP servers if your client needs that, then call Crow's list_sessions tool and show me how many sessions it returned.

            Docs: \(docsURL)#local-client-stdio
            """
        return [
            "id": .string("local_stdio"),
            "title": .string("Local client (stdio)"),
            "summary": .string("An MCP client on this machine that can launch a command, such as Claude Code, Claude Desktop or Cursor. Needs no URL and no token."),
            "ready": .bool(true),
            "missing": .array([]),
            "command": .string("crow mcp serve"),
            "claude_add": .string(claudeAdd),
            "snippet": .string(snippet),
            "prompt": .string(prompt),
            "docs": .string("\(docsURL)#local-client-stdio"),
        ]
    }

    static func httpCase(
        id: String, title: String, summary: String, url: String,
        missing: [Missing], anchor: String
    ) -> [String: JSONValue] {
        let header = "Authorization: Bearer \(tokenPlaceholder)"
        let snippet = """
            {
              "mcpServers": {
                "crow": {
                  "type": "http",
                  "url": "\(url)",
                  "headers": { "Authorization": "Bearer \(tokenPlaceholder)" }
                }
              }
            }
            """
        let claudeAdd =
            "claude mcp add --transport http crow \(url) --header \"Authorization: Bearer \(tokenPlaceholder)\""
        let prompt = """
            Connect this coding agent to Crow's MCP server over Streamable HTTP.

            URL: \(url)
            Header: \(header)
            \(tokenNote)

            If you are Claude Code, run:
              \(claudeAdd)

            Otherwise, add this server to your MCP client configuration:
            \(snippet)

            Then call Crow's list_sessions tool and show me how many sessions it returned. A 401 means the token is wrong, expired or revoked.

            Docs: \(docsURL)#\(anchor)
            """
        return [
            "id": .string(id),
            "title": .string(title),
            "summary": .string(summary),
            "ready": .bool(missing.isEmpty),
            "missing": .array(missing.map { .string($0.rawValue) }),
            "url": .string(url),
            "header": .string(header),
            "claude_add": .string(claudeAdd),
            "snippet": .string(snippet),
            "prompt": .string(prompt),
            "docs": .string("\(docsURL)#\(anchor)"),
        ]
    }

    static func connectorCase(url: String, missing: [Missing]) -> [String: JSONValue] {
        let steps = [
            "Set a web password (`crow web-password set`). Crow's consent page asks for it before it issues a token.",
            "Publish /mcp and the OAuth paths over public HTTPS, for example with Tailscale Funnel on its own port, so the web UI stays private. The URL here is the public URL; if the Funnel port differs, use that.",
            "In claude.ai open Settings → Connectors → Add custom connector, name it Crow and enter \(url). Leave the OAuth client ID and secret empty.",
            "Click Connect and approve on Crow's consent page with the web password and the scopes you want.",
        ]
        return [
            "id": .string("claude_connector"),
            "title": .string("Claude connector"),
            "summary": .string("Claude on the web, Desktop or mobile. It runs in Anthropic's cloud and signs in with OAuth, so it needs a public HTTPS URL and a web password, and no token."),
            "ready": .bool(missing.isEmpty),
            "missing": .array(missing.map { .string($0.rawValue) }),
            "url": .string(url),
            "steps": .array(steps.map(JSONValue.string)),
            "docs": .string("\(docsURL)#claude-connectors-desktop-mobile-web"),
        ]
    }
}

/// The last origin a request reached Crow at through a trusted proxy (CROW-1705),
/// kept in memory for `mcp-connect-get`. `nil` until one arrives, and again after
/// a restart.
///
/// Only a loopback peer that sends `X-Forwarded-Host` counts: that is how
/// `tailscale serve`, ngrok and cloudflared reach `crowd`, and it is the same
/// trust ``MCPOAuthOrigin/derive(hostHeader:forwardedHost:forwardedProto:peerIsLoopback:)``
/// gives those headers. A direct peer could name any host it liked, so its
/// headers are never recorded. The daemon records only requests that passed
/// web auth or carried a valid MCP token, so a stranger can't plant an origin.
public final class MCPSeenOrigin: @unchecked Sendable {
    /// The daemon's one instance.
    public static let shared = MCPSeenOrigin()

    private let lock = NSLock()
    private var value: String?

    public init() {}

    public var current: String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    /// The origin to record for a request, or `nil` when it must not be.
    public static func trustedOrigin(
        forwardedHost: String?, forwardedProto: String?, peerIsLoopback: Bool
    ) -> MCPOAuthOrigin? {
        guard peerIsLoopback, MCPOAuth.firstListValue(forwardedHost) != nil else { return nil }
        return MCPOAuthOrigin.derive(
            hostHeader: nil, forwardedHost: forwardedHost,
            forwardedProto: forwardedProto, peerIsLoopback: true)
    }

    /// Record a request's origin when it came through a trusted proxy.
    public func record(forwardedHost: String?, forwardedProto: String?, peerIsLoopback: Bool) {
        guard let origin = Self.trustedOrigin(
            forwardedHost: forwardedHost, forwardedProto: forwardedProto,
            peerIsLoopback: peerIsLoopback)
        else { return }
        lock.lock()
        value = origin.origin
        lock.unlock()
    }
}
