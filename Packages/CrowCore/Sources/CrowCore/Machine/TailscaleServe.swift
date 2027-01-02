import Foundation

// What `tailscale serve` sends where, and whose each port is (ADR 0056).
//
// The rules for whose a port is, and for when a route may be set or removed,
// are ported from T3 Code's `packages/tailscale/src/tailscale.ts`:
//
//   MIT License
//
//   Copyright (c) 2026 T3 Tools Inc.
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

/// The Tailscale switch in Settings → Web access (`crow tailscale on`).
///
/// Kept in `machine.json`, not `config.json`: a copied config must not open
/// another machine. Written only by the local-only `tailscale-serve-set` RPC
/// and by crowd.
public struct TailscaleServeSettings: Codable, Sendable, Equatable {
    /// A tailnet, as this machine sees it.
    public struct Tailnet: Codable, Sendable, Equatable {
        /// `example.ts.net`.
        public var name: String
        /// Tailscale's id for this machine there. Another tailnet gives it
        /// another one.
        public var nodeID: String

        public init(name: String, nodeID: String) {
            self.name = name
            self.nodeID = nodeID
        }

        /// The tailnet `node` is on, where `node` is this machine.
        public init(of node: TailscaleStatus.Node) {
            self.init(name: node.tailnet, nodeID: node.id)
        }

        /// Either is enough: an admin can rename a tailnet, and signing in
        /// anew can give the machine a new id.
        public func isSame(as other: Tailnet) -> Bool { (!name.isEmpty && name == other.name) || nodeID == other.nodeID }

        enum CodingKeys: String, CodingKey {
            case name
            case nodeID = "node_id"
        }
    }

    /// A route crowd made and hasn't taken away.
    public struct Route: Codable, Sendable, Equatable {
        public var tailnet: Tailnet
        /// The HTTPS port. Saved before the route is made, so one is never
        /// left behind unknown.
        public var port: Int
        /// The port crowd listened on then: a route to it is crowd's own, also
        /// after crowd moved to another.
        public var crowdPort: Int

        public init(tailnet: Tailnet, port: Int, crowdPort: Int) {
            self.tailnet = tailnet
            self.port = port
            self.crowdPort = crowdPort
        }

        enum CodingKeys: String, CodingKey {
            case tailnet, port
            case crowdPort = "crowd_port"
        }
    }

    public var enabled: Bool
    /// The tailnet it was turned on for. Nil while off, and until Tailscale is
    /// connected to one.
    public var tailnet: Tailnet?
    /// At most one per tailnet: Tailscale keeps what a machine serves apart
    /// for each.
    public var routes: [Route]

    public init(enabled: Bool = false, tailnet: Tailnet? = nil, routes: [Route] = []) {
        self.enabled = enabled
        self.tailnet = tailnet
        self.routes = routes
    }

    public func route(on tailnet: Tailnet) -> Route? { routes.first { $0.tailnet.isSame(as: tailnet) } }
}

/// What `tailscale serve status --json` says, cut to what Crow uses.
public struct TailscaleServe: Sendable, Equatable {
    /// One path of one address, and what it opens.
    public struct Route: Sendable, Equatable {
        public var host: String
        public var port: Int
        public var path: String
        /// Where requests go. Nil for a folder, a text or anything else.
        public var proxy: String?
        public var https: Bool
    }

    /// Whose a port is.
    public enum Holder: Sendable, Equatable {
        case nobody
        /// Its root opens crowd under this machine's present name.
        case crowd
        /// Crowd's own, but it doesn't open crowd now: it goes to the port
        /// crowd had before, or is under a name this machine had before.
        case stale
        /// Anything else, also when only one of its paths is.
        case other
    }

    public var routes: [Route] = []
    /// Ports that pass raw TCP on, or belong to a `tailscale serve` still
    /// running in a terminal. Nothing can be added to either.
    public var closedPorts: Set<Int> = []
    public var usedPorts: Set<Int> = []
    /// Ports Tailscale Funnel opens to the internet.
    public var publicPorts: Set<Int> = []

    public init() {}

    /// Nil when it isn't this JSON, or a part of it has another shape: a port
    /// that can't be read must not look free. A machine that serves nothing
    /// prints `{}` or `null`.
    public static func parse(_ data: Data) -> TailscaleServe? {
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return nil }
        if raw is NSNull { return TailscaleServe() }
        guard let root = raw as? [String: Any], let foreground = section(root, "Foreground") else { return nil }
        var out = TailscaleServe()
        guard out.read(root, foreground: false) else { return nil }
        for value in foreground.values {
            guard let config = value as? [String: Any], out.read(config, foreground: true) else { return nil }
        }
        return out
    }

    private mutating func read(_ config: [String: Any], foreground: Bool) -> Bool {
        guard let tcp = Self.section(config, "TCP"), let web = Self.section(config, "Web"),
              let funnel = Self.section(config, "AllowFunnel") else { return false }
        for (key, value) in tcp {
            guard let port = Int(key), let handler = value as? [String: Any] else { return false }
            usedPorts.insert(port)
            if foreground || handler["TCPForward"] != nil { closedPorts.insert(port) }
        }
        for (site, value) in web {
            guard let (host, port) = Self.hostAndPort(site), let entry = value as? [String: Any],
                  let handlers = Self.section(entry, "Handlers") else { return false }
            usedPorts.insert(port)
            if foreground { closedPorts.insert(port) }
            let https = (tcp[String(port)] as? [String: Any])?["HTTPS"] as? Bool == true
            for (path, handler) in handlers {
                routes.append(Route(
                    host: host, port: port, path: path,
                    proxy: (handler as? [String: Any])?["Proxy"] as? String, https: https))
            }
        }
        for (site, on) in funnel where on as? Bool != false {
            guard let (_, port) = Self.hostAndPort(site) else { return false }
            publicPorts.insert(port)
        }
        return true
    }

    /// An absent or null part is empty; one of another type is nil.
    private static func section(_ object: [String: Any], _ key: String) -> [String: Any]? {
        guard let value = object[key], !(value is NSNull) else { return [:] }
        return value as? [String: Any]
    }

    private static func hostAndPort(_ site: String) -> (String, Int)? {
        guard let colon = site.lastIndex(of: ":"), let port = Int(site[site.index(after: colon)...]) else { return nil }
        let host = String(site[..<colon])
        return (TailscaleStatus.hostName(host) ?? host.lowercased(), port)
    }

    // MARK: Whose it is

    /// The ports whose root opens crowd over HTTPS at `dnsName`, 443 first.
    public func crowdPorts(dnsName: String, crowdPort: Int) -> [Int] {
        Set(routes.filter { Self.isRoot($0, dnsName: dnsName, crowdPorts: [crowdPort]) }.map(\.port))
            .sorted { ($0 != 443 ? 1 : 0, $0) < ($1 != 443 ? 1 : 0, $1) }
    }

    /// Whether the root of `port` at `dnsName` goes to one of `crowdPorts`.
    public func hasCrowdRoot(on port: Int, dnsName: String, crowdPorts: [Int]) -> Bool {
        routes.contains { $0.port == port && Self.isRoot($0, dnsName: dnsName, crowdPorts: crowdPorts) }
    }

    /// Whose `port` is. `formerPort` is the one crowd had when it made its
    /// route.
    ///
    /// A port with another app on any path counts as that app's: a page there
    /// would share Crow's origin, and with it the signed-in browser. Unless
    /// its root is crowd's already, set up by hand or before the app came:
    /// then ``otherPaths(on:dnsName:crowdPort:)`` says who shares it.
    public func holder(of port: Int, dnsName: String, crowdPort: Int, formerPort: Int? = nil) -> Holder {
        guard usedPorts.contains(port) else { return .nobody }
        guard !closedPorts.contains(port) else { return .other }
        if hasCrowdRoot(on: port, dnsName: dnsName, crowdPorts: [crowdPort]) { return .crowd }
        let own: [Int] = [crowdPort, formerPort].compactMap { $0 }
        if hasCrowdRoot(on: port, dnsName: dnsName, crowdPorts: own) { return .stale }
        let here = routes.filter { $0.port == port }
        let allOurs = !here.isEmpty && here.allSatisfy { route in
            Self.localTarget(route.proxy).map { own.contains($0.port) } ?? false
        }
        return allOurs ? .stale : .other
    }

    /// The paths of crowd's own address that open something else. Their pages
    /// share Crow's origin.
    public func otherPaths(on port: Int, dnsName: String, crowdPort: Int) -> [String] {
        routes.filter { $0.port == port && $0.host == dnsName && Self.localTarget($0.proxy)?.port != crowdPort }
            .map(\.path).sorted()
    }

    private static func isRoot(_ route: Route, dnsName: String, crowdPorts: [Int]) -> Bool {
        guard route.https, route.path == "/", route.host == dnsName, let target = localTarget(route.proxy) else { return false }
        return target.isWholeSite && crowdPorts.contains(target.port)
    }

    /// Where a proxy target goes when that is plain HTTP on this machine, as
    /// crowd is. Nil for anything else.
    private static func localTarget(_ proxy: String?) -> (port: Int, isWholeSite: Bool)? {
        guard let proxy, let url = URLComponents(string: proxy.contains("://") ? proxy : "http://\(proxy)"),
              url.scheme?.lowercased() == "http", let port = url.port, let host = url.host?.lowercased(),
              ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) else { return nil }
        return (port, url.path.isEmpty || url.path == "/")
    }

    /// `https://mac-mini.example.ts.net`, with the port unless it is 443.
    public static func url(dnsName: String, port: Int) -> String {
        "https://\(dnsName)" + (port == 443 ? "" : ":\(port)")
    }
}
