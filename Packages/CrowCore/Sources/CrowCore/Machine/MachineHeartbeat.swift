import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a heartbeat tells Corveil about this machine (crow#1821): the body of
/// `PUT {base}/api/crow/machines/{machine_id}`. Every field is a description
/// Corveil stores as an untrusted hint; the owner comes from the API key.
public struct MachineHeartbeatBody: Codable, Sendable, Equatable {
    public struct Capabilities: Codable, Sendable, Equatable {
        /// What this machine accepts from Corveil's dispatch queue (crow#1824):
        /// sent only while `machines.dispatch` is on. Corveil checks a claim
        /// against `workspaces` and `agent_kinds`; this block tells the
        /// owner's other machines whether this one takes work at all.
        public struct Dispatch: Codable, Sendable, Equatable {
            public var enabled: Bool
            public var workspaces: [String]
            /// The modes it accepts: `work`, `explore`, `review`, `manager`.
            public var kinds: [String]

            public init(enabled: Bool, workspaces: [String], kinds: [String]) {
                self.enabled = enabled
                self.workspaces = workspaces
                self.kinds = kinds
            }
        }

        /// The workspaces on this machine that upload to this destination.
        public var workspaces: [String]
        /// The coding agents installed on this machine (`claude-code`, `codex`, …).
        public var agentKinds: [String]
        /// Nil (left out of the body) while `machines.dispatch` is off.
        public var dispatch: Dispatch?

        public init(workspaces: [String], agentKinds: [String], dispatch: Dispatch? = nil) {
            self.workspaces = workspaces
            self.agentKinds = agentKinds
            self.dispatch = dispatch
        }

        enum CodingKeys: String, CodingKey {
            case workspaces
            case agentKinds = "agent_kinds"
            case dispatch
        }
    }

    public var label: String
    /// `macOS 26.2.0`, `Linux 6.8.0`.
    public var os: String
    /// `arm64`, `x86_64`.
    public var arch: String
    /// The `X-Crow-Version` value: `<version>+<short sha>`.
    public var crowVersion: String
    /// True when the machine has no battery: a desktop or server that stays up.
    public var alwaysOn: Bool
    public var capabilities: Capabilities
    /// This machine's cores, CPU and memory (crow#1832), for the picker on
    /// the owner's other machines. Nil (left out of the body) while
    /// `machines.picker` is off.
    public var resources: HostResources?
    /// Where this machine's own Crow answers on the operator's tailnet (ADR
    /// 0055). Corveil shows it to the machine's owner only. Nil (left out of
    /// the body, which clears it in Corveil) while `machines.tailnet` is off or
    /// nothing serves crowd there.
    public var webURL: String?

    public init(
        label: String, os: String, arch: String, crowVersion: String, alwaysOn: Bool,
        capabilities: Capabilities, resources: HostResources? = nil, webURL: String? = nil
    ) {
        self.label = label
        self.os = os
        self.arch = arch
        self.crowVersion = crowVersion
        self.alwaysOn = alwaysOn
        self.capabilities = capabilities
        self.resources = resources
        self.webURL = webURL
    }

    enum CodingKeys: String, CodingKey {
        case label, os, arch
        case crowVersion = "crow_version"
        case alwaysOn = "always_on"
        case capabilities
        case resources
        case webURL = "web_url"
    }
}

/// How one heartbeat went.
public enum MachineHeartbeatResult: Sendable, Equatable {
    /// 2xx: registered (201) or seen again (200).
    case ok
    /// Corveil's `crow_machines` feature is off for the key's org: a 403 or
    /// 404 whose error type is `feature_disabled`. Retrying every 30 s can't
    /// help, so the destination pauses, and is checked again every
    /// ``MachineHeartbeat/pausedRetry`` in case the org turns it on.
    case featureDisabled
    /// 409: another member of the org already registered this machine id. A
    /// machine never changes owner, so this destination pauses too.
    case conflict
    /// Any other 4xx. Backs off; a later attempt may succeed once the key or
    /// the server is fixed.
    case rejected(status: Int, message: String?)
    /// 408, 429, 5xx or a transport error. Backs off.
    case transient(status: Int?, message: String?)

    /// Whether the destination should pause: until the flag or config
    /// changes, and for `featureDisabled` also until its hourly check.
    public var pauses: Bool {
        self == .featureDisabled || self == .conflict
    }

    /// A one-line description for `crow machine show` and the log. Never holds
    /// a credential: it is built from the status and Corveil's error message.
    public var errorText: String? {
        switch self {
        case .ok: return nil
        case .featureDisabled: return "feature_disabled: machine registration is not enabled for this organization"
        case .conflict: return "conflict: this machine id is registered to another member of the organization"
        case .rejected(let status, let message):
            // Status 0: crowd never sent it (the request couldn't be built).
            let head = status > 0 ? "HTTP \(status)" : "not sent"
            return head + (message.map { ": \($0)" } ?? "")
        case .transient(let status, let message):
            let head = status.map { "HTTP \($0)" } ?? "network error"
            return head + (message.map { ": \($0)" } ?? "")
        }
    }
}

/// Performs one heartbeat request: returns the status and body, or throws on a
/// transport error. Injected so the heartbeat is testable without a server.
public protocol MachineHeartbeatTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> (status: Int, body: Data)
}

/// The default transport, backed by `URLSession`.
public struct URLSessionHeartbeatTransport: MachineHeartbeatTransport {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func perform(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (http.statusCode, data)
    }
}

/// The machine heartbeat's pure parts (crow#1821): the request, how a response
/// reads, and the backoff. The loop that sends it lives in crowd.
public enum MachineHeartbeat {
    /// Seconds between heartbeats to a healthy destination. Corveil counts a
    /// machine online when it was seen within 90 s: three heartbeats.
    public static let interval: TimeInterval = 30
    /// The longest wait between attempts to a failing destination.
    public static let maxBackoff: TimeInterval = 15 * 60
    /// How often a destination paused by `feature_disabled` is checked again,
    /// so an org that turns the machine registry on reaches running machines
    /// within the hour, with nobody touching them.
    public static let pausedRetry: TimeInterval = 60 * 60
    /// Corveil refuses more than these; crowd sends at most this many.
    public static let maxWorkspaces = 64
    public static let maxAgentKinds = 16
    /// Corveil refuses the whole heartbeat (400) when one entry is longer
    /// than this many UTF-8 bytes, so crowd leaves such an entry out.
    public static let maxWorkspaceNameBytes = 128
    public static let maxAgentKindBytes = 64
    /// Longest Corveil error message kept for `last_error`.
    static let maxMessageLength = 200

    /// The heartbeat request. Pure, like `TranscriptUploader.makeRequest`, so
    /// the URL, headers and body are unit-tested. Nil when `baseURL` is blank
    /// or unparseable, the key is blank, or `machineID` isn't a UUID.
    public static func makeRequest(
        baseURL: String, apiKey: String, machineID: String, body: MachineHeartbeatBody
    ) -> URLRequest? {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespaces)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        // A UUID needs no escaping in a path. It is sent as stored, so the
        // registry and the upload hint name the machine the same way.
        guard !trimmedBase.isEmpty, !trimmedKey.isEmpty, UUID(uuidString: machineID) != nil else { return nil }
        let base = trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase
        guard let url = URL(string: "\(base)/api/crow/machines/\(machineID)"),
              url.scheme == "https" || url.scheme == "http", url.host != nil
        else { return nil }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(normalized(body)) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 15
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = data
        return request
    }

    /// `body` with its lists deduplicated, sorted and cut to Corveil's limits,
    /// so a machine with many workspaces, or one long workspace name, still
    /// heartbeats instead of drawing a 400. An entry over its byte limit is
    /// left out, not shortened: a cut name would name no workspace. The
    /// resources sample is kept inside Corveil's ranges the same way.
    public static func normalized(_ body: MachineHeartbeatBody) -> MachineHeartbeatBody {
        var out = body
        out.resources = body.resources?.clampedForCorveil()
        out.capabilities = .init(
            workspaces: list(body.capabilities.workspaces, max: maxWorkspaces, maxBytes: maxWorkspaceNameBytes),
            agentKinds: list(body.capabilities.agentKinds, max: maxAgentKinds, maxBytes: maxAgentKindBytes),
            dispatch: body.capabilities.dispatch.map { d in
                .init(enabled: d.enabled,
                      workspaces: list(d.workspaces, max: maxWorkspaces, maxBytes: maxWorkspaceNameBytes),
                      kinds: list(d.kinds, max: MachineDispatchMode.allCases.count, maxBytes: maxAgentKindBytes))
            })
        return out
    }

    /// The workspaces a heartbeat names, as ``normalized(_:)`` cuts them.
    /// Corveil checks a dispatch claim against the last heartbeat, so the
    /// dispatch poller lists with these too: a run it lists is one the claim
    /// can take.
    public static func advertised(workspaces: [String]) -> [String] {
        list(workspaces, max: maxWorkspaces, maxBytes: maxWorkspaceNameBytes)
    }

    /// The agent kinds a heartbeat names, as ``normalized(_:)`` cuts them.
    public static func advertised(agentKinds: [String]) -> [String] {
        list(agentKinds, max: maxAgentKinds, maxBytes: maxAgentKindBytes)
    }

    private static func list(_ values: [String], max: Int, maxBytes: Int) -> [String] {
        Array(Set(trimmed(values).filter { $0.utf8.count <= maxBytes }).sorted().prefix(max))
    }

    /// The entries ``normalized(_:)`` leaves out for being too long, sorted,
    /// so crowd can say which ones Corveil won't see.
    public static func tooLong(_ body: MachineHeartbeatBody) -> (workspaces: [String], agentKinds: [String]) {
        func over(_ values: [String], _ maxBytes: Int) -> [String] {
            Array(Set(trimmed(values).filter { $0.utf8.count > maxBytes })).sorted()
        }
        return (over(body.capabilities.workspaces, maxWorkspaceNameBytes),
                over(body.capabilities.agentKinds, maxAgentKindBytes))
    }

    private static func trimmed(_ values: [String]) -> [String] {
        values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Read a response. `body` is Corveil's `{"error":{"message","type"}}`
    /// envelope on an error.
    public static func classify(status: Int, body: Data) -> MachineHeartbeatResult {
        switch status {
        case 200...299: return .ok
        case 408, 429, 500...599: return .transient(status: status, message: errorMessage(body))
        case 409: return .conflict
        case 403, 404:
            // Corveil answers a gated-off feature with 404 (so it looks like a
            // missing route) and a body naming it; 403 is accepted too.
            if errorType(body) == "feature_disabled" { return .featureDisabled }
            return .rejected(status: status, message: errorMessage(body))
        default: return .rejected(status: status, message: errorMessage(body))
        }
    }

    /// The wait before the next attempt after `failures` failures in a row:
    /// twice the interval, doubling, up to ``maxBackoff``. The interval itself
    /// with no failures.
    public static func delay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return interval }
        let doublings = min(failures, 10)
        return min(maxBackoff, interval * pow(2, Double(doublings)))
    }

    /// Corveil's error type (`feature_disabled`, `invalid_request`, …).
    static func errorType(_ body: Data) -> String? {
        envelope(body)?["type"] as? String
    }

    /// Corveil's error message, control characters dropped, cut to
    /// ``maxMessageLength``.
    static func errorMessage(_ body: Data) -> String? {
        guard let raw = envelope(body)?["message"] as? String else { return nil }
        let cleaned = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(maxMessageLength))
    }

    private static func envelope(_ body: Data) -> [String: Any]? {
        guard !body.isEmpty, body.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return nil }
        return object["error"] as? [String: Any]
    }

    /// `text` with every non-empty secret replaced, so a message can't carry a
    /// key into a log line even if a server echoed one back. Anything else
    /// shaped like a Corveil credential goes too: a run token, say, or another
    /// gateway's key.
    public static func redacting(_ text: String, _ secrets: [String]) -> String {
        TranscriptRedactor.redact(secrets.reduce(text) { text, secret in
            let s = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? text : text.replacingOccurrences(of: s, with: "[redacted]")
        })
    }
}
