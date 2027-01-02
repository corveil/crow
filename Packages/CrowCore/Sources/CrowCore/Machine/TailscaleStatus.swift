import Foundation

// Finding the operator's other Crows on Tailscale (ADR 0055), behind the
// `machines.tailnet` trial flag. This file reads what the `tailscale` command
// prints; crowd's TailnetPeerService runs it and asks each machine.

extension ExperimentSpec {
    /// Find the operator's other Crows through Tailscale, and be found.
    ///
    /// While on, crowd reads `tailscale status` once a minute and asks each of
    /// the operator's online machines for its ``CrowPeerDescriptor``, answers
    /// the same question itself, and sends this machine's tailnet address to
    /// Corveil as `web_url` with the heartbeat (which needs
    /// ``machinesIdentity``). Two machines find each other only with the flag
    /// on at both.
    public static let machinesTailnet = ExperimentSpec(
        key: "machines.tailnet",
        summary: "Find your other Crows on Tailscale without typing an address (crow machines peers), let them find "
            + "this one, and send this machine's tailnet address to Corveil with its heartbeat.",
        owner: "dhilgaertner",
        metric: "Of the operator's machines that run Crow, the share crow machines peers lists as reachable while "
            + "they are online (target: all), and addresses typed by hand (target: none).",
        scope: .global,
        issue: 2117)
}

/// What `tailscale status --json` says, cut to what Crow uses.
///
/// Tailscale doesn't promise this format, so every field is optional on the
/// way in, and one that is missing or of another type reads as unknown.
public struct TailscaleStatus: Sendable, Equatable {
    /// How traffic reaches a machine right now.
    public enum Path: String, Sendable, Equatable {
        case direct
        /// Through one of Tailscale's relays, or another machine acting as one.
        case relayed
    }

    public struct Node: Sendable, Equatable {
        /// Tailscale's own id for the machine. A machine that later takes this
        /// one's name has another.
        public var id: String
        /// The first part of ``dnsName``: `mac-mini`. The host name isn't used:
        /// iOS reports `localhost`, and it ignores a rename in Tailscale.
        public var name: String
        /// `mac-mini.example.ts.net`, with no final dot.
        public var dnsName: String
        /// As Tailscale spells it: `macOS`, `linux`, `iOS`.
        public var os: String
        public var online: Bool
        /// Nil while online, and when Tailscale doesn't know.
        public var lastSeen: Date?
        /// The login name of the user it belongs to. Nil for a tagged machine.
        public var owner: String?
        /// Nil while no traffic flows, when Tailscale hasn't picked one.
        public var path: Path?
        /// Whether it may be one of the operator's: on this machine's own
        /// tailnet, and their own user's or tagged, which belongs to no user.
        public var isOperators: Bool

        public init(
            id: String, name: String, dnsName: String, os: String, online: Bool, lastSeen: Date? = nil,
            owner: String? = nil, path: Path? = nil, isOperators: Bool = true
        ) {
            self.id = id
            self.name = name
            self.dnsName = dnsName
            self.os = os
            self.online = online
            self.lastSeen = lastSeen
            self.owner = owner
            self.path = path
            self.isOperators = isOperators
        }

        /// crowd runs on macOS and Linux only.
        public var canRunCrow: Bool { ["macos", "linux"].contains(os.lowercased()) }

        /// Where its Crow answers when `tailscale serve` is set up the usual
        /// way: HTTPS on port 443 of its tailnet name.
        public var webURL: String { "https://\(dnsName)" }
    }

    /// `Running`, `Stopped`, `NeedsLogin`, …
    public var state: String
    /// This machine.
    public var this: Node?
    public var peers: [Node]

    public var isRunning: Bool { state == "Running" }

    public init(state: String, this: Node?, peers: [Node]) {
        self.state = state
        self.this = this
        self.peers = peers
    }

    /// Nil when it isn't Tailscale's JSON. A machine with no id or no usable
    /// DNS name is left out.
    public static func parse(_ data: Data) -> TailscaleStatus? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = object["BackendState"] as? String else { return nil }
        let users = object["User"] as? [String: Any] ?? [:]
        let own = object["Self"] as? [String: Any]
        let ownUser = own.flatMap { userID($0) }
        let thisIsTagged = own.map(isTagged) ?? false
        let ownTailnet = (own?["DNSName"] as? String).flatMap(hostName).map(tailnet)

        func node(_ raw: [String: Any]) -> Node? {
            guard let id = raw["ID"] as? String, !id.isEmpty,
                  let dnsName = (raw["DNSName"] as? String).flatMap(hostName) else { return nil }
            let online = raw["Online"] as? Bool ?? false
            let tagged = isTagged(raw)
            let user = userID(raw)
            // A machine shared from another tailnet keeps that one's name.
            // (`ShareeNode` marks the people a machine of ours is shared to.)
            let here = tailnet(dnsName) == ownTailnet
            // A tagged machine of ours doesn't know whose it is, so any
            // machine of this tailnet may be the operator's.
            let sameUser = thisIsTagged || tagged || (user != nil && user == ownUser)
            return Node(
                id: id, name: String(dnsName.prefix { $0 != "." }), dnsName: dnsName,
                os: raw["OS"] as? String ?? "", online: online,
                lastSeen: online ? nil : (raw["LastSeen"] as? String).flatMap(date),
                owner: tagged ? nil : user.flatMap { (users[$0] as? [String: Any])?["LoginName"] as? String },
                path: path(raw),
                isOperators: here && sameUser)
        }
        let peers = (object["Peer"] as? [String: Any] ?? [:]).values
            .compactMap { ($0 as? [String: Any]).flatMap(node) }
            .sorted { ($0.dnsName, $0.id) < ($1.dnsName, $1.id) }
        return TailscaleStatus(state: state, this: own.flatMap(node), peers: peers)
    }

    /// The address at which `tailscale serve` sends HTTPS traffic for `dnsName`
    /// to crowd on `port`, from `tailscale serve status --json`; nil when it
    /// doesn't. Only a whole site counts, since Crow's pages need the root
    /// path. Port 443 first, where other Crows look.
    public static func serveURL(_ data: Data, dnsName: String, port: Int) -> String? {
        let ports = servedPorts(data, dnsName: dnsName, port: port)
        return (ports.contains(443) ? 443 : ports.first).map { siteURL(dnsName, port: $0) }
    }

    /// `https://<dnsName>`, with the port when it isn't HTTPS's own.
    public static func siteURL(_ dnsName: String, port: Int) -> String {
        "https://\(dnsName)" + (port == 443 ? "" : ":\(port)")
    }

    /// Every port on which ``serveURL(_:dnsName:port:)``'s rule holds, lowest
    /// first.
    public static func servedPorts(_ data: Data, dnsName: String, port: Int) -> [Int] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        // `tailscale serve` without `--bg` keeps its setup under `Foreground`,
        // one per running command.
        let configs = [object] + (object["Foreground"] as? [String: Any] ?? [:]).values.compactMap { $0 as? [String: Any] }
        var ports: Set<Int> = []
        for config in configs {
            let tcp = config["TCP"] as? [String: Any] ?? [:]
            for (site, value) in config["Web"] as? [String: Any] ?? [:] {
                guard let colon = site.lastIndex(of: ":"), let served = Int(site[site.index(after: colon)...]),
                      hostName(String(site[..<colon])) == dnsName,
                      (tcp[String(served)] as? [String: Any])?["HTTPS"] as? Bool == true,
                      let handlers = (value as? [String: Any])?["Handlers"] as? [String: Any],
                      let proxy = (handlers["/"] as? [String: Any])?["Proxy"] as? String,
                      isCrowd(proxy, port: port)
                else { continue }
                ports.insert(served)
            }
        }
        return ports.sorted()
    }

    /// Whether a serve target is crowd: plain HTTP to this machine, on its port.
    private static func isCrowd(_ target: String, port: Int) -> Bool {
        guard let url = URLComponents(string: target.contains("://") ? target : "http://\(target)"),
              url.scheme?.lowercased() == "http", url.port == port, url.path.isEmpty || url.path == "/",
              let host = url.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    /// A DNS name in lower case with no final dot, or nil when it isn't one. It
    /// goes into a URL, so nothing but letters, digits, `-` and `.` passes.
    static func hostName(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, parts.count >= 2,
              parts.allSatisfy({ part in
                  !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return nil }
        return name
    }

    /// `example.ts.net` of `mac-mini.example.ts.net`.
    private static func tailnet(_ dnsName: String) -> Substring {
        dnsName.drop { $0 != "." }.dropFirst()
    }

    private static func isTagged(_ raw: [String: Any]) -> Bool {
        !((raw["Tags"] as? [Any])?.isEmpty ?? true)
    }

    private static func userID(_ raw: [String: Any]) -> String? {
        (raw["UserID"] as? NSNumber)?.stringValue
    }

    /// `CurAddr` is set while traffic flows directly. Otherwise `Relay` is only
    /// the machine's nearest relay, in use while it is `Active`.
    private static func path(_ raw: [String: Any]) -> Path? {
        func text(_ key: String) -> Bool { !((raw[key] as? String)?.isEmpty ?? true) }
        if text("CurAddr") { return .direct }
        if text("PeerRelay") { return .relayed }
        return (raw["Active"] as? Bool ?? false) && text("Relay") ? .relayed : nil
    }

    /// Tailscale writes `0001-01-01T00:00:00Z` for never.
    private static func date(_ raw: String) -> Date? {
        MachinePicker.parseDate(raw).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }
}
