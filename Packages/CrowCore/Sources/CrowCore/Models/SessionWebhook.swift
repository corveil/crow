import Foundation

/// How a webhook's body is written (ADR 0054).
public enum WebhookFormat: String, Codable, Sendable, CaseIterable {
    /// Crow's own JSON: the session, and the agent's reply in `response`.
    case json
    /// Slack's incoming webhooks: `{"text": …}`.
    case slack
    /// Discord's webhooks: `{"content": …}`.
    case discord

    /// The format an address takes when none is named.
    public static func detected(for url: URL) -> WebhookFormat {
        switch url.host?.lowercased() {
        case "hooks.slack.com", "hooks.slack-gov.com": .slack
        case "discord.com", "discordapp.com": url.path.hasPrefix("/api/webhooks/") ? .discord : .json
        default: .json
        }
    }
}

/// The checks a webhook passes before it is stored.
public enum WebhookRules {
    /// The route value that sends nothing, so no webhook can have the name.
    public static let off = "off"
    /// The route value that removes a route. Reserved for the same reason.
    public static let inherit = "inherit"

    public static let maxHeaders = 20

    /// Letters, digits, `-` and `_`, up to 40: it is typed in the CLI.
    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 40 && ![off, inherit].contains(name.lowercased())
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// The address, or nil. HTTPS, or plain HTTP to this machine only: the body
    /// holds what the agent said.
    public static func url(_ raw: String) -> URL? {
        guard raw.utf8.count <= 2048, !raw.contains(where: \.isWhitespace),
              let url = URL(string: raw), let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        switch url.scheme?.lowercased() {
        case "https": return url
        case "http": return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) ? url : nil
        default: return nil
        }
    }

    /// Whether a header can be sent: a token for a name, one line for a value,
    /// and not one Crow or HTTP itself sets.
    public static func isValidHeader(name: String, value: String) -> Bool {
        let extra = "!#$%&'*+-.^_`|~"
        guard !name.isEmpty, name.count <= 100, !value.isEmpty, value.utf8.count <= 4096,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }),
              !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return false }
        return !["host", "content-length", "content-type", "transfer-encoding", "connection"].contains(name.lowercased())
    }
}

/// Where a session's webhook was chosen.
public enum WebhookScope: String, Sendable, CaseIterable {
    case session, repo, workspace, `default`
}

/// Which webhook a finished session goes to. Each value is a webhook's name or
/// ``WebhookRules/off``. The nearest one wins and replaces the others: the
/// session's, its repo's, its workspace's, then the default.
public struct WebhookRoutes: Codable, Sendable, Equatable {
    public var `default`: String?
    /// By workspace id, so a rename keeps the route.
    public var workspaces: [String: String]
    /// By `owner/repo`, lowercased.
    public var repos: [String: String]
    /// By session id.
    public var sessions: [String: String]

    public init(
        default: String? = nil, workspaces: [String: String] = [:], repos: [String: String] = [:],
        sessions: [String: String] = [:]
    ) {
        self.default = `default`
        self.workspaces = workspaces
        self.repos = repos
        self.sessions = sessions
    }

    public struct Choice: Sendable, Equatable {
        /// The webhook's name; nil when nothing is sent.
        public var webhook: String?
        /// The route that decided. Nil when no route covers the session.
        public var scope: WebhookScope?
    }

    /// The webhook for a session. A Manager follows only its own route: it
    /// finishes a turn at every message, and the default isn't about it.
    public func choice(for session: WebhookSession) -> Choice {
        var candidates: [(WebhookScope, String?)] = [(.session, sessions[session.id.uuidString])]
        if session.kind != SessionKind.manager.rawValue {
            candidates += [
                (.repo, session.repo.flatMap { repos[$0.lowercased()] }),
                (.workspace, session.workspaceID.flatMap { workspaces[$0.uuidString] }),
                (.default, self.default),
            ]
        }
        for case (let scope, let name?) in candidates {
            return Choice(webhook: name == WebhookRules.off ? nil : name, scope: scope)
        }
        return Choice(webhook: nil, scope: nil)
    }

    /// What still sends to the webhook named `name`, in words.
    public func users(of name: String) -> [String] {
        (self.default == name ? ["the default"] : [])
            + workspaces.filter { $0.value == name }.keys.sorted().map { "workspace \($0)" }
            + repos.filter { $0.value == name }.keys.sorted().map { "repo \($0)" }
            + sessions.filter { $0.value == name }.keys.sorted().map { "session \($0)" }
    }
}

/// What a webhook says about a session.
public struct WebhookSession: Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var kind: String
    public var agent: String
    public var workspaceID: UUID?
    public var workspace: String?
    /// `owner/repo`.
    public var repo: String?
    public var ticketURL: String?
    public var prURL: String?

    public init(
        id: UUID, name: String, kind: String = SessionKind.work.rawValue, agent: String = "",
        workspaceID: UUID? = nil, workspace: String? = nil, repo: String? = nil,
        ticketURL: String? = nil, prURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.agent = agent
        self.workspaceID = workspaceID
        self.workspace = workspace
        self.repo = repo
        self.ticketURL = ticketURL
        self.prURL = prURL
    }
}

/// One finished turn, or something that began to wait on the operator, as a
/// webhook gets it.
public struct WebhookMessage: Sendable, Equatable {
    public enum Event: String, Sendable {
        case done = "session.done"
        /// The session began to wait on the operator: a question, an approval,
        /// an approved PR on Ask me (``SessionNeedKind``).
        case needsYou = "session.needs_you"
        case test
    }

    /// The most of a reply each format carries, in UTF-16 units. Slack cuts a
    /// message at 40,000 characters and Discord refuses one over 2,000, so
    /// theirs leave room for the lines around the reply.
    public static let maxJSONResponse = 200_000
    static let maxSlackResponse = 30_000
    static let maxDiscordContent = 2_000

    public var id: UUID
    public var event: Event
    public var at: Date
    public var session: WebhookSession
    /// The agent's last message. Nil when its harness doesn't report it.
    public var response: String?
    /// What it newly waits on the operator for. Only with ``Event/needsYou``.
    public var needs: [SessionNeed]

    public init(
        id: UUID = UUID(), event: Event = .done, at: Date, session: WebhookSession, response: String?,
        needs: [SessionNeed] = []
    ) {
        self.id = id
        self.event = event
        self.at = at
        self.session = session
        self.response = response
        self.needs = needs
    }

    public func body(_ format: WebhookFormat) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        switch format {
        case .json: return try encoder.encode(jsonBody)
        case .slack: return try encoder.encode(["text": slackText])
        case .discord: return try encoder.encode(DiscordBody(content: discordText))
        }
    }

    // MARK: - JSON

    private struct JSONBody: Encodable {
        struct Session: Encodable {
            var id, name, kind, agent: String
            var workspace, repo, ticket_url, pr_url: String?
        }
        struct Need: Encodable {
            var kind, message: String
            var since: String?
        }
        var event, delivery_id, occurred_at: String
        var session: Session
        var needs: [Need]?
        var response: String?
        var response_truncated: Bool

        enum CodingKeys: String, CodingKey {
            case event, delivery_id, occurred_at, session, needs, response, response_truncated
        }

        // `response` is always there: null says the harness gave none.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(event, forKey: .event)
            try c.encode(delivery_id, forKey: .delivery_id)
            try c.encode(occurred_at, forKey: .occurred_at)
            try c.encode(session, forKey: .session)
            try c.encodeIfPresent(needs, forKey: .needs)
            try c.encode(response, forKey: .response)
            try c.encode(response_truncated, forKey: .response_truncated)
        }
    }

    private var jsonBody: JSONBody {
        let clipped = response.map { Self.clip($0, to: Self.maxJSONResponse) }
        return JSONBody(
            event: event.rawValue, delivery_id: id.uuidString,
            occurred_at: SharedISO8601.plain.string(from: at),
            session: .init(
                id: session.id.uuidString, name: session.name, kind: session.kind, agent: session.agent,
                workspace: session.workspace, repo: session.repo, ticket_url: session.ticketURL, pr_url: session.prURL),
            needs: event == .needsYou ? needs.map {
                .init(kind: $0.kind.rawValue, message: $0.message, since: $0.since.map(SharedISO8601.plain.string(from:)))
            } : nil,
            response: clipped, response_truncated: clipped != response)
    }

    // MARK: - Chat

    /// `&`, `<` and `>` escaped, as Slack asks. It also keeps an agent's
    /// `<!channel>` from notifying everyone.
    private var slackText: String {
        func escaped(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        var lines = ["*\(escaped(headline))*"]
        if let text = chatText { lines.append(escaped(Self.clip(text, to: Self.maxSlackResponse))) }
        lines += links.map(escaped)
        return lines.joined(separator: "\n")
    }

    private struct DiscordBody: Encodable {
        struct Mentions: Encodable { var parse: [String] = [] }
        var content: String
        /// No mention in the text notifies anyone.
        var allowed_mentions = Mentions()
    }

    private var discordText: String {
        let head = Self.clip("**\(headline)**", to: 300)
        let tail = links.joined(separator: "\n")
        let room = Self.maxDiscordContent - head.utf16.count - tail.utf16.count - 2
        guard room > 0 else { return Self.clip(head, to: Self.maxDiscordContent) }
        return [head, chatText.map { Self.clip($0, to: room) }, tail.isEmpty ? nil : tail]
            .compactMap { $0 }.joined(separator: "\n")
    }

    private var headline: String {
        switch event {
        case .done: "\(session.name) is done"
        case .needsYou: "\(session.name) needs you"
        case .test: "Crow webhook test"
        }
    }

    /// The reply, or what the session waits for.
    private var chatText: String? {
        event == .needsYou ? needs.map(\.message).joined(separator: "\n") : response
    }

    private var links: [String] { [session.prURL ?? session.ticketURL].compactMap { $0 } }

    /// At most `limit` UTF-16 units, never cutting a character in two.
    static func clip(_ text: String, to limit: Int) -> String {
        guard text.utf16.count > limit else { return text }
        var out = "", used = 1
        for character in text {
            used += character.utf16.count
            if used > limit { break }
            out.append(character)
        }
        return out + "…"
    }
}
