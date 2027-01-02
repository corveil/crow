import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// Where an MCP client should connect (CROW-1705): `mcp-connect-get` and
/// `mcp-public-url-set`, behind `crow mcp connect` and `crow mcp public-url`.
///
/// Own file (CROW-1134) so `makeCommandRouter` stays a thin assembler.
///
/// `mcp-connect-get` is local-only on `/rpc`
/// (``RPCWebSocketHandler/localOnlyDenial(for:devRoot:)``), gated beside the
/// `mcp-token-*` verbs whose count it reports. A remote browser builds its
/// Settings panel from `get-config` and its own address instead.
///
/// `mcp-public-url-set` is not gated: `publicURL` is not a secret, and a remote
/// browser can already write it through `set-config`. Both paths validate with
/// ``PublicURL/normalize(_:)``.
func makeMCPConnectHandlers(
    devRoot: String,
    httpHost: String,
    httpPort: Int,
    seenOrigin: MCPSeenOrigin,
    tailscaleURL: @escaping @Sendable () async -> String? = { nil }
) -> [String: CommandRouter.Handler] {
    [
        "mcp-connect-get": { _ in
            let config = ConfigStore.loadConfig(devRoot: devRoot) ?? AppConfig()
            // A value written by hand into config.json that doesn't validate is
            // reported as unset rather than handed to a client as a URL.
            let publicURL = try? PublicURL.normalizeOptional(config.publicURL)
            return MCPConnectInfo.payload(MCPConnectInfo.Inputs(
                boundHost: httpHost,
                port: httpPort,
                publicURL: publicURL,
                seenOrigin: seenOrigin.current,
                tailscaleURL: await tailscaleURL(),
                webPasswordSet: !(config.webAuth?.hashB64.isEmpty ?? true),
                activeTokenCount: MCPConnectInfo.activeTokenCount(config.mcpTokens)))
        },
        // Set (`url`) or clear (`clear: true`) the public URL. Exactly one.
        "mcp-public-url-set": { params in
            let clear = params["clear"]?.boolValue ?? false
            let raw = params["url"]?.stringValue
            guard clear != (raw != nil) else {
                throw DaemonRPCError.invalidParams("pass exactly one of url or clear: true")
            }
            var normalized: String?
            if let raw {
                do {
                    normalized = try PublicURL.normalize(raw)
                } catch let error as PublicURL.Invalid {
                    throw DaemonRPCError.invalidParams(error.message)
                }
            }
            return try mutateConfig(devRoot: devRoot) { config -> [String: JSONValue] in
                config.publicURL = normalized
                return [
                    "saved": .bool(true),
                    "public_url": normalized.map(JSONValue.string) ?? .null,
                ]
            }
        },
    ]
}
