import Foundation

/// Validation for ``AppConfig/publicURL`` (CROW-1705): the address Crow is reached
/// at from off this machine, which `crow mcp connect` and Settings → Web access
/// build the remote MCP URLs from.
///
/// It is an `https` **origin**: scheme, host and an optional port, nothing else.
/// Every URL Crow derives from it appends a path (`/mcp`), so a path here would
/// produce `https://host/crow/mcp`, which no route serves. Plain `http` is
/// refused because every remote case needs TLS: the web password and the MCP
/// bearer token cross the network, and Claude's connectors accept only `https`.
///
/// One validator for every write path (the CLI, the `mcp-public-url-set` RPC and
/// `set-config`), so they cannot disagree about what is stored.
public enum PublicURL {

    /// Why a value was refused, in words the CLI and the Settings panel show as is.
    public struct Invalid: Error, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    /// The canonical form of `raw`: trimmed, scheme and host lowercased, a single
    /// trailing `/` dropped, and `:443` dropped since it is `https`'s default.
    ///
    /// - Throws: ``Invalid`` for anything that is not an `https` origin.
    public static func normalize(_ raw: String) throws -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Invalid("The public URL is empty") }
        if text.hasSuffix("/") { text.removeLast() }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased()
        else { throw Invalid("'\(raw)' is not a URL. Use an origin such as https://crow.example.ts.net") }
        guard scheme == "https" else {
            throw Invalid("The public URL must use https (got \(scheme)://): remote MCP clients need TLS")
        }
        guard var host = components.host?.lowercased(), !host.isEmpty else {
            throw Invalid("'\(raw)' has no host. Use an origin such as https://crow.example.ts.net")
        }
        guard components.user == nil, components.password == nil else {
            throw Invalid("The public URL must not carry a username or password")
        }
        guard components.path.isEmpty, components.query == nil, components.fragment == nil else {
            throw Invalid(
                "The public URL is an origin only, with no path, query or fragment. "
                    + "Crow adds /mcp itself")
        }
        guard host.allSatisfy({ $0.isLetter || $0.isNumber || "-.:[]".contains($0) }) else {
            throw Invalid("'\(host)' is not a valid host name")
        }
        // An IPv6 literal comes back from URLComponents without its brackets.
        if host.contains(":") && !host.hasPrefix("[") { host = "[\(host)]" }
        if let port = components.port {
            guard (1...65535).contains(port) else { throw Invalid("Port \(port) is out of range") }
            if port != 443 { host += ":\(port)" }
        }
        return "https://\(host)"
    }

    /// ``normalize(_:)`` for an optional stored value: `nil` and blank stay `nil`
    /// (no public URL), anything else must validate.
    public static func normalizeOptional(_ raw: String?) throws -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return try normalize(raw)
    }
}
