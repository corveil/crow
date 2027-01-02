import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A `crow-session` worker run (crow#1824): a session Corveil queued for one
/// of the requester's own machines (T11 of epic #1808).
///
/// Corveil's claimable listing carries only the routing fields (id, kind,
/// status, attempts, required caps); `GET /api/worker-runs/{id}` adds the
/// run's `input`, which holds the request. ``hasInput`` says which one this
/// was parsed from. Every input field is a hint from Corveil: crowd checks
/// each one against this machine's own allowlist before acting on it.
public struct CrowSessionRun: Sendable, Equatable {
    /// The worker-run kind Corveil queues a dispatch as.
    public static let kind = "crow-session"

    /// The run id, lowercased.
    public var id: String
    public var kind: String
    /// `queued` until a machine claims it.
    public var status: String
    public var attempts: Int
    /// `crow`, and `host:<machine id>` (pinned) or `ws:<workspace>` (any of
    /// the requester's machines with it), plus `agent:<kind>` when one was named.
    public var requiredCaps: [String]
    public var createdAt: Date?
    public var expiresAt: Date?

    /// Whether the run's `input` was read (a `GET`, not the listing).
    public var hasInput: Bool
    public var workspace: String?
    /// `work`, `explore`, `review` or `manager`.
    public var mode: String?
    public var ticketURL: String?
    public var prURL: String?
    public var prompt: String?
    public var repo: String?
    public var agent: String?
    /// The autonomy Corveil passed through, as compact JSON text.
    public var autonomyJSON: String?
    /// The Corveil user id who asked: stamped by Corveil, never from the body.
    public var requestedBy: String?
    /// Where the request came from: `interactive` for the owner's own
    /// `POST /api/crow/dispatch`; anything else (a decision kick-off) asks
    /// for approval here.
    public var source: String?

    public init(
        id: String, kind: String = CrowSessionRun.kind, status: String = "queued", attempts: Int = 0,
        requiredCaps: [String] = [], createdAt: Date? = nil, expiresAt: Date? = nil, hasInput: Bool = false,
        workspace: String? = nil, mode: String? = nil, ticketURL: String? = nil, prURL: String? = nil,
        prompt: String? = nil, repo: String? = nil, agent: String? = nil, autonomyJSON: String? = nil,
        requestedBy: String? = nil, source: String? = nil
    ) {
        self.id = id.lowercased()
        self.kind = kind
        self.status = status
        self.attempts = attempts
        self.requiredCaps = requiredCaps
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.hasInput = hasInput
        self.workspace = workspace
        self.mode = mode
        self.ticketURL = ticketURL
        self.prURL = prURL
        self.prompt = prompt
        self.repo = repo
        self.agent = agent
        self.autonomyJSON = autonomyJSON
        self.requestedBy = requestedBy
        self.source = source
    }

    /// The machine id a pinned run names (`host:<id>`), or nil.
    public var pinnedHost: String? { capValue("host:") }
    /// The workspace an `auto` run is routed by (`ws:<name>`), or nil.
    public var routedWorkspace: String? { capValue("ws:") }

    /// Whether the run is pinned to the machine `machineID`. Machine ids are
    /// UUIDs, compared without case.
    public func isPinned(to machineID: String) -> Bool {
        pinnedHost.map { $0.lowercased() == machineID.lowercased() } ?? false
    }

    /// The autonomy mode word, when `autonomy` was a string or an object with a
    /// string `mode`: `full-send`, `ask`, …. Nil otherwise.
    public var autonomyMode: String? {
        guard let text = autonomyJSON, let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return nil }
        if let s = value as? String { return s }
        return (value as? [String: Any])?["mode"] as? String
    }

    private func capValue(_ prefix: String) -> String? {
        requiredCaps.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    /// Parse one run object: a listing row or a `GET` body. Nil without an id.
    public static func parse(_ object: [String: Any]) -> CrowSessionRun? {
        guard let rawID = object["id"] as? String, UUID(uuidString: rawID) != nil else { return nil }
        func string(_ o: [String: Any], _ key: String) -> String? {
            guard let s = o[key] as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : s
        }
        var run = CrowSessionRun(
            id: rawID,
            kind: string(object, "kind") ?? "",
            status: string(object, "status") ?? "",
            attempts: (object["attempts"] as? Int) ?? (object["attempts"] as? NSNumber)?.intValue ?? 0,
            requiredCaps: (object["required_caps"] as? [Any])?.compactMap { $0 as? String } ?? [],
            createdAt: string(object, "created_at").flatMap(parseDate),
            expiresAt: string(object, "expires_at").flatMap(parseDate))
        if let input = object["input"] as? [String: Any] {
            run.hasInput = true
            run.workspace = string(input, "workspace")
            run.mode = string(input, "mode")
            run.ticketURL = string(input, "ticket_url")
            run.prURL = string(input, "pr_url")
            run.prompt = string(input, "prompt")
            run.repo = string(input, "repo")
            run.agent = string(input, "agent")
            run.requestedBy = string(input, "requested_by")
            run.source = string(input, "source")
            if let autonomy = input["autonomy"], !(autonomy is NSNull),
               let data = try? JSONSerialization.data(
                withJSONObject: autonomy, options: [.fragmentsAllowed, .sortedKeys]) {
                run.autonomyJSON = String(decoding: data, as: UTF8.self)
            }
        }
        return run
    }

    /// The runs in a listing body, `{"runs": [...]}`. Rows that don't parse
    /// are skipped.
    public static func parseList(_ body: Data) -> [CrowSessionRun] {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rows = object["runs"] as? [Any] else { return [] }
        return rows.compactMap { ($0 as? [String: Any]).flatMap(parse) }
    }

    /// One run from a `GET` body.
    public static func parseOne(_ body: Data) -> CrowSessionRun? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any]).flatMap(parse)
    }

    static func parseDate(_ raw: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFraction.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

/// A switch Corveil keeps per org that a request here needs on. With it off,
/// Corveil answers `feature_disabled` and doesn't say which switch it was, so
/// the caller names the one behind the route it asked.
public enum CorveilFeature: String, Sendable, CaseIterable {
    /// `/api/crow/machines`: registering, the heartbeat and the list.
    case machines = "crow_machines"
    /// `POST /api/crow/dispatch`: queueing a session for a machine.
    case dispatch = "crow_dispatch"
    /// `/api/crow/fleet`: each machine's live sessions.
    case fleet = "crow_fleet"

    /// What it switches on, in words.
    public var summary: String {
        switch self {
        case .machines: return "the machine registry"
        case .dispatch: return "sending sessions to machines"
        case .fleet: return "the Crows page"
        }
    }

    /// "Corveil's crow_machines switch (the machine registry) is off for this
    /// org". Nil, a route Crow knows no switch for, names none.
    public static func offText(_ feature: CorveilFeature?) -> String {
        guard let feature else { return "a Corveil feature this needs is off for this org" }
        return "Corveil's \(feature.rawValue) switch (\(feature.summary)) is off for this org"
    }
}

/// A Corveil HTTP answer: the status and the body, with Corveil's error
/// envelope (`{"error":{"message","type"}}`) read out.
public struct CorveilReply: Sendable, Equatable {
    public let status: Int
    public let body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }

    public var ok: Bool { (200...299).contains(status) }
    /// 408, 429 or 5xx: worth trying again later.
    public var transient: Bool { status == 408 || status == 429 || (500...599).contains(status) }
    /// Corveil's error type: `feature_disabled`, `not_your_machine`, `conflict`, ….
    public var errorType: String? { MachineHeartbeat.errorType(body) }
    /// Corveil's error message, control characters dropped and cut short.
    public var errorMessage: String? { MachineHeartbeat.errorMessage(body) }
    /// A Corveil feature is off for the key's org: which one depends on the
    /// route that was asked (``CorveilFeature``).
    public var featureDisabled: Bool { (status == 403 || status == 404) && errorType == "feature_disabled" }

    /// One line for a log or an error: never holds a credential.
    public var errorText: String {
        "HTTP \(status)" + (errorMessage.map { ": \($0)" } ?? "")
    }
}

/// The Corveil calls behind dispatch (crow#1824), as pure request builders so
/// the URL, headers and body are unit-tested. Every one sends the key as
/// `Authorization: Bearer`, like the heartbeat; each returns nil for a blank
/// or non-http(s) base URL, a blank credential, or a run id that isn't a UUID.
public enum CorveilDispatchAPI {
    /// A machine claims as `crow:<machine id>`: what Corveil's claim check
    /// matches against the registered machine.
    public static func workerID(machineID: String) -> String { "crow:\(machineID)" }

    /// The caps a machine advertises when it lists claimable runs. Corveil
    /// returns only runs whose required caps are all among these.
    public static func caps(machineID: String, workspaces: [String], agents: [String]) -> [String] {
        ["crow", "host:\(machineID)"]
            + Array(Set(workspaces)).sorted().map { "ws:\($0)" }
            + Array(Set(agents)).sorted().map { "agent:\($0)" }
    }

    /// `GET {base}/api/auth/whoami`: the user (and org) the key belongs to,
    /// which a run's `requested_by` must match.
    public static func whoami(baseURL: String, apiKey: String) -> URLRequest? {
        request(baseURL: baseURL, path: "/api/auth/whoami", method: "GET", bearer: apiKey)
    }

    /// `GET {base}/api/worker-runs?claimable=true&kind=crow-session&caps=…`:
    /// the caller's own queued dispatches this machine's caps match.
    public static func listClaimable(baseURL: String, apiKey: String, caps: [String], limit: Int = 25) -> URLRequest? {
        request(baseURL: baseURL, path: "/api/worker-runs", query: [
            ("claimable", "true"), ("kind", CrowSessionRun.kind),
            ("caps", caps.joined(separator: ",")), ("limit", String(limit)),
        ], method: "GET", bearer: apiKey)
    }

    /// `GET {base}/api/worker-runs/{id}`: the run with its input.
    public static func getRun(baseURL: String, apiKey: String, runID: String) -> URLRequest? {
        guard let id = uuid(runID) else { return nil }
        return request(baseURL: baseURL, path: "/api/worker-runs/\(id)", method: "GET", bearer: apiKey)
    }

    /// `POST {base}/api/worker-runs/{id}/claim`.
    public static func claim(
        baseURL: String, apiKey: String, runID: String, workerID: String, leaseSeconds: Int
    ) -> URLRequest? {
        guard let id = uuid(runID) else { return nil }
        return request(baseURL: baseURL, path: "/api/worker-runs/\(id)/claim", method: "POST", bearer: apiKey,
                       json: ["worker_id": workerID, "lease_seconds": leaseSeconds])
    }

    /// `POST {base}/api/worker-runs/{id}/heartbeat`. `credential` is the run
    /// token the claim returned, or the key when it returned none.
    public static func heartbeat(
        baseURL: String, credential: String, runID: String, workerID: String, leaseSeconds: Int
    ) -> URLRequest? {
        guard let id = uuid(runID) else { return nil }
        return request(baseURL: baseURL, path: "/api/worker-runs/\(id)/heartbeat", method: "POST",
                       bearer: credential, json: ["worker_id": workerID, "lease_seconds": leaseSeconds])
    }

    /// `POST {base}/api/worker-runs/{id}/complete`: `output` on success
    /// (`{session_id, machine_uid, session_name}`), or a non-retryable
    /// `error` naming why nothing started. No title or content: every member
    /// of the org can list a run's title, and the session's name is the
    /// requester's.
    public static func complete(
        baseURL: String, credential: String, runID: String, workerID: String,
        output: [String: String]? = nil, error: String? = nil
    ) -> URLRequest? {
        guard let id = uuid(runID) else { return nil }
        var body: [String: Any] = ["worker_id": workerID]
        if let error {
            body["error"] = error
            body["retryable"] = false
        } else if let output {
            body["output"] = output
        }
        return request(baseURL: baseURL, path: "/api/worker-runs/\(id)/complete", method: "POST",
                       bearer: credential, json: body)
    }

    /// `GET {base}/api/crow/machines`: the caller's own registered machines.
    public static func machines(baseURL: String, apiKey: String) -> URLRequest? {
        request(baseURL: baseURL, path: "/api/crow/machines", method: "GET", bearer: apiKey)
    }

    /// `GET {base}/api/crow/fleet?scope=mine`: the live sessions each of the
    /// caller's own machines pushed (crow#1825). `window` bounds only the
    /// activity history, which Crow doesn't read, so it is the shortest Corveil
    /// takes.
    public static func fleet(baseURL: String, apiKey: String) -> URLRequest? {
        request(baseURL: baseURL, path: "/api/crow/fleet", query: [("scope", "mine"), ("window", "5m")],
                method: "GET", bearer: apiKey)
    }

    /// The session fields read from a fleet answer. What a session asks or is
    /// doing now is conversation content, so it is not among them.
    static let fleetSessionFields = [
        "name", "kind", "status", "agent_kind", "activity", "activity_since", "stuck_reasons", "repo", "workspace",
        "ticket_url", "pr_url", "last_seen_at", "stale",
    ]

    /// The live sessions of the caller's own machines in a ``fleet`` answer, by
    /// the machine's registry id, lowercased (`id` in ``machines``). Nil when
    /// the body isn't one. A machine with none is listed with an empty array,
    /// and Corveil can't say whether that means idle or not sending.
    public static func parseFleetSessions(_ body: Data) -> [String: [[String: Any]]]? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let machines = object["machines"] as? [Any] else { return nil }
        var out: [String: [[String: Any]]] = [:]
        for case let machine as [String: Any] in machines {
            guard let id = machine["id"] as? String, machine["is_yours"] as? Bool == true else { continue }
            out[id.lowercased()] = (machine["sessions"] as? [Any] ?? []).compactMap { any in
                guard let s = any as? [String: Any], let uid = s["session_uid"] as? String,
                      s["activity"] is String else { return nil }
                var row: [String: Any] = ["id": uid]
                for key in fleetSessionFields { if let value = s[key], !(value is NSNull) { row[key] = value } }
                return row
            }
        }
        return out
    }

    /// What `crow dispatch` asks Corveil to queue: `POST /api/crow/dispatch`'s
    /// body. Corveil decodes it strictly, so only these keys are sent, and an
    /// absent one is left out rather than sent as null.
    public struct EnqueueBody: Sendable, Equatable {
        public var workspace: String
        public var mode: String?
        public var ticketURL: String?
        public var prURL: String?
        public var prompt: String?
        public var repo: String?
        public var agent: String?
        public var autonomy: String?
        /// A machine's registry id or machine id, or `auto`.
        public var target: String?
        /// Seconds, or a duration such as `24h`.
        public var expiresIn: String?

        public init(
            workspace: String, mode: String? = nil, ticketURL: String? = nil, prURL: String? = nil,
            prompt: String? = nil, repo: String? = nil, agent: String? = nil, autonomy: String? = nil,
            target: String? = nil, expiresIn: String? = nil
        ) {
            self.workspace = workspace
            self.mode = mode
            self.ticketURL = ticketURL
            self.prURL = prURL
            self.prompt = prompt
            self.repo = repo
            self.agent = agent
            self.autonomy = autonomy
            self.target = target
            self.expiresIn = expiresIn
        }

        var json: [String: Any] {
            var o: [String: Any] = ["workspace": workspace]
            let pairs: [(String, String?)] = [
                ("mode", mode), ("ticket_url", ticketURL), ("pr_url", prURL), ("prompt", prompt),
                ("repo", repo), ("agent", agent), ("autonomy", autonomy), ("target", target),
            ]
            for (key, value) in pairs { if let value { o[key] = value } }
            if let expiresIn {
                // A bare number is seconds; anything else is a duration string.
                if let seconds = Int(expiresIn) { o["expires_in"] = seconds } else { o["expires_in"] = expiresIn }
            }
            return o
        }
    }

    /// `POST {base}/api/crow/dispatch`: queue a session for one of the key
    /// owner's machines.
    public static func enqueue(baseURL: String, apiKey: String, body: EnqueueBody) -> URLRequest? {
        request(baseURL: baseURL, path: "/api/crow/dispatch", method: "POST", bearer: apiKey, json: body.json)
    }

    // MARK: - Building

    static func uuid(_ raw: String) -> String? {
        UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)).map { $0.uuidString.lowercased() }
    }

    /// Characters left as they are in a query value. Everything else is
    /// percent-encoded, `+` included: Corveil's Go server reads a bare `+` as
    /// a space.
    static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~:,")
        return set
    }()

    static func request(
        baseURL: String, path: String, query: [(String, String)] = [], method: String, bearer: String,
        json: [String: Any]? = nil
    ) -> URLRequest? {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespaces)
        let key = bearer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty, !key.isEmpty else { return nil }
        let base = trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase
        var text = base + path
        if !query.isEmpty {
            text += "?" + query.map { name, value in
                name + "=" + (value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? "")
            }.joined(separator: "&")
        }
        guard let url = URL(string: text), url.scheme == "https" || url.scheme == "http", url.host != nil
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let json {
            guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else {
                return nil
            }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
        }
        return request
    }
}
