import CrowCore
import Foundation

// The guards ADR 0019's "session writes over MCP" amendment (CROW-1561) puts
// on every MCP write that reaches an agent. CROW-1562 builds them for
// `sessions:prompt`; `sessions:status` (CROW-1564) and `sessions:spawn`
// (CROW-1563, `MCPSessionSpawn.swift`) reuse the same pieces rather than
// growing their own:
//
// - ``MCPCaller`` / ``MCPWriteOrigin``: who is calling, as the transport
//   authenticated it, carried to crowd in the RPC's `mcp_origin` param.
// - ``MCPAuditLine``: the one `crowd.log` line per call (decision 3a).
// - ``MCPRemoteMarker``: the `[via MCP: <label> <id>] ` prefix (3b).
// - ``MCPRateLimiter``: in-memory limits keyed on the approved credential (3c).
// - ``MCPAgentPaneCheck``: "is the agent, not a shell, in that pane" (decision 2).
// - ``MCPPromptText``: what caller text may contain before it is pasted.
//
// The per-session opt-out (3d) is `Session.mcpWritesBlocked`, checked by the
// RPC handlers that receive an `mcp_origin`.

/// Who is calling the MCP server, as the transport authenticated it (CROW-1562).
///
/// The daemon's `/mcp` route builds this from the bearer token it matched; `crow
/// mcp serve` passes ``stdio``. A tool never reads it from the wire, so a remote
/// caller cannot claim to be another credential or to be local.
public struct MCPCaller: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// `crow mcp serve` over the 0600 Unix socket. Not rate limited: its
        /// caller can already run `crow send`.
        case stdio
        /// A token from `crow mcp token mint`.
        case token
        /// An access token issued under an OAuth grant (CROW-1465).
        case oauth
        /// A Corveil dispatch run crowd's poller took for this machine
        /// (crow#1824). Not an MCP client: crowd starts the session through
        /// the same guarded RPC modes, so it gets the audit line, the URL
        /// rules, the primary's opt-out and the pane check. Its credential is
        /// the run id, and the dispatch opt-in's own hourly budget stands in
        /// for the per-grant rate limit.
        case dispatch
    }

    public var kind: Kind
    /// The credential the operator approved: the OAuth grant's id, or the
    /// minted token's id. Rate limits are keyed on this, never on the access
    /// token, which an OAuth refresh replaces every hour. Nil for stdio.
    public var credentialID: UUID?
    /// The token that arrived. For OAuth this is the hour-long access token,
    /// so it differs from ``credentialID``. Nil for stdio.
    public var tokenID: UUID?
    /// The token's name, or the OAuth client's self-chosen `client_name`.
    /// Untrusted for OAuth: ``MCPRemoteMarker`` sanitizes it before use.
    public var label: String
    /// The token's display prefix (not a secret), for the audit line.
    public var tokenPrefix: String?
    /// The Crow session a stdio caller runs in: `crow mcp serve`'s own
    /// `$CROW_SESSION_ID`, read from its environment, never from a tool
    /// argument (crow#1820). Used only to record the parent of a session a
    /// spawn tool creates, never to pick a workspace or to authorize. Always
    /// nil for a token or OAuth caller, which isn't a Crow session, so it can
    /// only be set at construction, where that rule is applied.
    public let sessionID: UUID?

    public init(
        kind: Kind, credentialID: UUID?, tokenID: UUID?, label: String, tokenPrefix: String?,
        sessionID: UUID? = nil
    ) {
        self.kind = kind
        self.credentialID = credentialID
        self.tokenID = tokenID
        self.label = label
        self.tokenPrefix = tokenPrefix
        self.sessionID = kind == .stdio ? sessionID : nil
    }

    /// A local `crow mcp serve` caller.
    public static let stdio = MCPCaller(
        kind: .stdio, credentialID: nil, tokenID: nil, label: "stdio", tokenPrefix: nil)

    /// A local `crow mcp serve` caller running inside the Crow session
    /// `session` (crow#1820).
    public static func stdio(session: UUID?) -> MCPCaller {
        MCPCaller(kind: .stdio, credentialID: nil, tokenID: nil, label: "stdio", tokenPrefix: nil, sessionID: session)
    }

    /// A Corveil dispatch run (crow#1824): the run id is the credential, so
    /// the audit line and the marker name the run.
    public static func dispatch(runID: UUID) -> MCPCaller {
        MCPCaller(kind: .dispatch, credentialID: runID, tokenID: nil, label: "Corveil dispatch", tokenPrefix: nil)
    }

    /// The caller behind a matched token record: an OAuth access token when it
    /// carries a grant id, a minted token otherwise.
    public init(record: MCPTokenRecord) {
        if let grantID = record.grantID {
            self.init(kind: .oauth, credentialID: grantID, tokenID: record.id,
                      label: record.name, tokenPrefix: record.prefix)
        } else {
            self.init(kind: .token, credentialID: record.id, tokenID: record.id,
                      label: record.name, tokenPrefix: record.prefix)
        }
    }
}

/// An MCP caller plus the tool it called: what a guarded RPC receives as its
/// `mcp_origin` param (CROW-1562).
///
/// Its presence is what switches `send` and `answer-question` into their MCP
/// mode, with every guard on. The tool layer always sets it; a local caller
/// (the CLI, the web UI) never does, and gets the RPC's ordinary behavior.
public struct MCPWriteOrigin: Sendable, Equatable {
    public static let paramKey = "mcp_origin"

    public var caller: MCPCaller
    /// The MCP tool name, e.g. `send_prompt`.
    public var tool: String

    public init(caller: MCPCaller, tool: String) {
        self.caller = caller
        self.tool = tool
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = [
            "kind": .string(caller.kind.rawValue),
            "label": .string(caller.label),
            "tool": .string(tool),
        ]
        if let v = caller.credentialID { o["credential_id"] = .string(v.uuidString) }
        if let v = caller.tokenID { o["token_id"] = .string(v.uuidString) }
        if let v = caller.tokenPrefix { o["token_prefix"] = .string(v) }
        if let v = caller.sessionID { o["session_id"] = .string(v.uuidString) }
        return .object(o)
    }

    /// Nil when the param is absent. Throws ``Malformed`` when it is present
    /// but unreadable, so a broken origin is refused rather than read as "no
    /// origin" and handled as a local call with no guards.
    public static func from(params: [String: JSONValue]) throws -> MCPWriteOrigin? {
        guard let raw = params[paramKey], raw != .null else { return nil }
        guard let o = raw.objectValue,
              let kind = o["kind"]?.stringValue.flatMap(MCPCaller.Kind.init(rawValue:)),
              let tool = o["tool"]?.stringValue, !tool.isEmpty else {
            throw Malformed()
        }
        func uuid(_ key: String) throws -> UUID? {
            guard let v = o[key], v != .null else { return nil }
            guard let s = v.stringValue, let id = UUID(uuidString: s) else { throw Malformed() }
            return id
        }
        let credentialID = try uuid("credential_id")
        // A remote kind without the credential it is keyed on would slip past
        // the rate limiter, so it is refused outright.
        if kind != .stdio, credentialID == nil { throw Malformed() }
        // The calling session (crow#1820) is lineage only, so an unreadable
        // one reads as none rather than refusing the call. `MCPCaller` drops
        // it for any kind but stdio.
        let sessionID = o["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
        return MCPWriteOrigin(
            caller: MCPCaller(
                kind: kind,
                credentialID: credentialID,
                tokenID: try uuid("token_id"),
                label: o["label"]?.stringValue ?? "",
                tokenPrefix: o["token_prefix"]?.stringValue,
                sessionID: sessionID),
            tool: tool)
    }

    public struct Malformed: Error, LocalizedError {
        public var errorDescription: String? { "mcp_origin is malformed" }
    }
}

/// The `[via MCP: <label> <id>] ` prefix on caller text (ADR 0019, CROW-1561 3b).
///
/// It tells the agent and the operator that text came over MCP, and, because
/// the delivered text then never starts with `!` or `/`, keeps a prompt from
/// entering Claude Code's bash mode or invoking a slash command. It is a label,
/// not an authentication: anyone typing locally can forge it.
public enum MCPRemoteMarker {
    /// Cap on the label, in characters, before the short id.
    public static let maxLabelLength = 32

    /// An OAuth client chooses its own `client_name`, so the label is cleaned:
    /// control characters and brackets go, whitespace runs collapse to one
    /// space, and it is capped. A label that cleans to nothing reads "client".
    public static func sanitizedLabel(_ raw: String) -> String {
        let banned: Set<Character> = ["[", "]", "(", ")", "{", "}", "<", ">"]
        var out = ""
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            let c = Character(scalar)
            if MCPPromptText.isControl(scalar) || c.isWhitespace {
                pendingSpace = !out.isEmpty
                continue
            }
            if banned.contains(c) { continue }
            if pendingSpace { out.append(" "); pendingSpace = false }
            out.unicodeScalars.append(scalar)
        }
        let capped = String(out.prefix(maxLabelLength)).trimmingCharacters(in: .whitespaces)
        return capped.isEmpty ? "client" : capped
    }

    /// The first 8 characters of the credential's id, lowercased: enough to
    /// match a marker to `crow mcp token list` without printing the whole id.
    public static func shortID(_ id: UUID) -> String {
        String(id.uuidString.lowercased().prefix(8))
    }

    /// `[via MCP: Claude 1a2b3c4d] `, or `[via MCP: stdio] ` for a local caller.
    /// A Corveil dispatch run reads `[via Corveil dispatch: <run id>] `, with
    /// the whole run id, so the agent and the operator can find the run.
    public static func prefix(for caller: MCPCaller) -> String {
        if caller.kind == .dispatch, let runID = caller.credentialID {
            return "[via Corveil dispatch: \(runID.uuidString.lowercased())] "
        }
        guard let credentialID = caller.credentialID, caller.kind != .stdio else {
            return "[via MCP: stdio] "
        }
        return "[via MCP: \(sanitizedLabel(caller.label)) \(shortID(credentialID))] "
    }

    public static func mark(_ text: String, caller: MCPCaller) -> String {
        prefix(for: caller) + text
    }
}

/// What a prompt typed into an agent over MCP may contain (ADR 0019,
/// CROW-1561 decision 2, widened by crow#1792).
///
/// Newlines and tabs are allowed, so a caller can send a list of steps or a
/// code snippet. On a terminal session the text reaches the agent as one
/// bracketed paste (`TmuxInput.sendText`), where a newline is text, not Enter,
/// and the tool presses the one Enter itself. Every other control character is
/// refused: above all ESC, since `ESC [ 201 ~` would end the bracketed paste
/// early and turn the rest of the text into keystrokes, and a bare carriage
/// return, which is Enter. `\r\n` is accepted and becomes `\n`
/// (``normalized(_:)``).
///
/// v1 allowed one line only, so that a pane that turned back into a shell
/// between the agent check and the paste would get one line, not several. That
/// never bought much: one line already runs whatever follows `;` or `&&` in a
/// shell. The guard that matters is the agent-in-pane check crowd runs right
/// before the paste, and it is unchanged.
///
/// Literal `\n` and `\t` two-character sequences are allowed too (a code
/// snippet often has them): MCP delivery never rewrites them, and if it did,
/// the result would be a newline or tab, which this check now allows anyway.
public enum MCPPromptText {
    public static let maxLength = 20_000

    /// A C0/C1 control character, or a Unicode line or paragraph separator.
    /// Format characters (a zero-width joiner inside an emoji) are allowed.
    public static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// A control character a prompt may still contain: a newline or a tab.
    public static func isAllowedWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\t"
    }

    /// `text` as it is checked and sent: each `\r\n` becomes `\n`, and
    /// newlines at either end are dropped (Crow presses the one Enter itself;
    /// a trailing newline would only sit in the agent's composer). A bare
    /// `\r` is left in place for ``problem(_:)`` to refuse.
    public static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
    }

    /// Why `text` can't be sent, or nil when it can. Pass it through
    /// ``normalized(_:)`` first, or a `\r\n` is refused as a bare `\r`.
    public static func problem(_ text: String) -> String? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "text is required" }
        if text.count > maxLength {
            return "text is \(text.count) characters; the limit is \(maxLength)"
        }
        if text.unicodeScalars.contains(where: { isControl($0) && !isAllowedWhitespace($0) }) {
            return "text can't contain control characters other than newlines and tabs "
                + "(no escape sequences, and no carriage return on its own: Crow presses Enter for you)"
        }
        return nil
    }
}

/// The `crowd.log` line every guarded MCP write produces (ADR 0019, CROW-1561
/// 3a). It answers "who sent that?" after the fact; the text itself is not
/// logged, only its length and SHA-256, because it is already in the agent's
/// transcript.
public enum MCPAuditLine {
    public static let tag = "[MCP write]"

    public static func format(
        origin: MCPWriteOrigin,
        sessionID: UUID?,
        text: String?,
        outcome: String,
        extra: [(String, String)] = []
    ) -> String {
        let c = origin.caller
        var fields: [(String, String)] = [
            ("tool", origin.tool),
            ("outcome", outcome),
            ("session", sessionID?.uuidString ?? "-"),
            ("via", c.kind.rawValue),
            ("credential", c.credentialID?.uuidString ?? "-"),
            ("token", c.tokenID?.uuidString ?? "-"),
            ("label", MCPRemoteMarker.sanitizedLabel(c.label)),
            ("token_prefix", c.tokenPrefix.map(MCPRemoteMarker.sanitizedLabel) ?? "-"),
        ]
        if let text {
            fields.append(("text_len", String(text.count)))
            fields.append(("text_sha256", SHA256Digest.hex(Array(text.utf8))))
        }
        fields.append(contentsOf: extra)
        return tag + " " + fields.map { key, value in "\(key)=\(quoted(value))" }.joined(separator: " ")
    }

    /// Values with spaces or quotes are quoted; control characters never reach
    /// the log, so one call is always one line.
    static func quoted(_ value: String) -> String {
        let clean = String(value.unicodeScalars.map {
            MCPPromptText.isControl($0) ? " " : Character($0)
        })
        guard clean.contains(where: { $0 == " " || $0 == "\"" }) || clean.isEmpty else { return clean }
        return "\"" + clean.replacingOccurrences(of: "\"", with: "'") + "\""
    }
}

/// In-memory rate limits for MCP writes, keyed on the credential the operator
/// approved (ADR 0019, CROW-1561 3c).
///
/// Counted over a sliding wall-clock window and reset when `crowd` restarts.
/// A stdio caller is never limited: it can already run `crow send`, so a limit
/// would gate nothing. They bound the blast radius of a leaked token or a
/// client stuck in a loop; they do not stop the first prompt.
public final class MCPRateLimiter: @unchecked Sendable {
    public struct Limit: Sendable, Equatable {
        public let count: Int
        public let window: TimeInterval
        /// How the limit reads in an error, e.g. "30 per hour per grant".
        public let label: String

        public init(count: Int, window: TimeInterval, label: String) {
            self.count = count
            self.window = window
            self.label = label
        }
    }

    public struct Policy: Sendable, Equatable {
        /// Calls per approved credential.
        public let perCredential: Limit?
        /// Calls per approved credential into one target session.
        public let perTargetSession: Limit?

        public init(perCredential: Limit?, perTargetSession: Limit?) {
            self.perCredential = perCredential
            self.perTargetSession = perTargetSession
        }
    }

    /// The starting values the amendment sets. `sessions:prompt`: 30 calls an
    /// hour per grant, and 6 a minute per grant into any one session.
    /// `sessions:status` has none (3c): no agent runs, so it is audited only.
    /// `sessions:spawn`: 3 calls an hour per grant, whichever of its tools
    /// (CROW-1563; `explore_todo` and `ticket_todo` too, #1496, and `spawn_child`,
    /// crow#1823). A spawn has no target session to count against.
    /// `sessions:merge` has `sessions:prompt`'s limits: each call may write a
    /// label on the PR and gives the agent a message.
    public static func policy(for scope: MCPScope) -> Policy? {
        switch scope {
        case .sessionsPrompt, .sessionsMerge:
            return Policy(
                perCredential: Limit(count: 30, window: 3600, label: "30 per hour per grant"),
                perTargetSession: Limit(count: 6, window: 60, label: "6 per minute per session"))
        case .sessionsSpawn:
            return Policy(
                perCredential: Limit(count: 3, window: 3600, label: "3 per hour per grant"),
                perTargetSession: nil)
        case .sessionsRead, .boardRead, .todosRead, .todosWrite, .transcriptsRead, .sessionsStatus:
            return nil
        }
    }

    /// The daemon's limiter. Tests make their own.
    public static let shared = MCPRateLimiter()

    /// One bucket's recent calls, and the window they count over.
    private struct Bucket {
        var window: TimeInterval
        var times: [Date]
    }

    private let lock = NSLock()
    private var hits: [String: Bucket] = [:]
    private let policyFor: @Sendable (MCPScope) -> Policy?

    public init(policy: @escaping @Sendable (MCPScope) -> Policy? = MCPRateLimiter.policy(for:)) {
        self.policyFor = policy
    }

    /// Admit one call, recording it, or say which limit it is over. Nil means
    /// admitted. A refused call is not recorded, so a client that waits out
    /// the window gets its full budget back.
    public func admit(
        caller: MCPCaller, scope: MCPScope, sessionID: UUID?, now: Date = Date()
    ) -> String? {
        // stdio can already run `crow send`; a dispatch run spent the
        // dispatch opt-in's own hourly budget before it got here (crow#1824).
        guard caller.kind != .stdio, caller.kind != .dispatch, let credential = caller.credentialID,
              let policy = policyFor(scope) else { return nil }
        let base = "\(scope.rawValue)|\(credential.uuidString)"
        var buckets: [(String, Limit)] = []
        if let limit = policy.perCredential { buckets.append((base, limit)) }
        if let limit = policy.perTargetSession, let sessionID {
            buckets.append((base + "|" + sessionID.uuidString, limit))
        }

        lock.lock()
        defer { lock.unlock() }
        prune(now)
        for (key, limit) in buckets {
            let recent = (hits[key]?.times ?? []).filter { now.timeIntervalSince($0) < limit.window }
            if recent.count >= limit.count {
                let retry = recent.first.map { max(1, Int((limit.window - now.timeIntervalSince($0)).rounded(.up))) } ?? 1
                return "Rate limit reached for \(scope.rawValue): \(limit.label). Try again in \(retry)s."
            }
        }
        for (key, limit) in buckets {
            let recent = (hits[key]?.times ?? []).filter { now.timeIntervalSince($0) < limit.window }
            hits[key] = Bucket(window: limit.window, times: recent + [now])
        }
        return nil
    }

    /// Drop buckets with no call left in their window. The per-session key
    /// takes any session id a caller names, real or not, so without this the
    /// table would grow for as long as crowd runs.
    private func prune(_ now: Date) {
        hits = hits.filter { _, bucket in
            bucket.times.last.map { now.timeIntervalSince($0) < bucket.window } ?? false
        }
    }

    /// How many buckets are held (tests).
    var bucketCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return hits.count
    }

    /// Forget everything (tests).
    public func reset() {
        lock.lock()
        hits.removeAll()
        lock.unlock()
    }
}

/// Whether the session's agent, and not a shell, owns its pane (ADR 0019,
/// CROW-1561 decision 2).
///
/// `tmux send-keys` bracket-pastes only when the pane's application turned
/// bracketed paste on; a shell that hasn't gets the bare text, and the Enter
/// runs it. The managed terminal *is* a shell once the agent has exited, so a
/// guarded write refuses unless Crow's agent state says the agent is up and
/// tmux reports a non-shell command in the pane.
public enum MCPAgentPaneCheck {
    /// Why text can't be typed into the pane, or nil when the agent owns it.
    /// `allowWaiting` lets `answer_question` through while the agent waits on
    /// its question; `send_prompt` refuses then, since typed text would land
    /// in the permission prompt or picker.
    public static func refusal(
        state: AgentReadinessState?, paneCommand: String?, allowWaiting: Bool
    ) -> String? {
        guard let state else { return "This session has no agent terminal." }
        guard let paneCommand, !paneCommand.trimmingCharacters(in: .whitespaces).isEmpty else {
            return "Crow can't confirm the agent is running: tmux didn't report what its pane is running."
        }
        if AgentReadiness.paneIsShell(paneCommand) || state == .exited {
            return "The agent isn't running: its pane is at a shell. Relaunch it in Crow first."
        }
        switch state {
        case .idle, .working:
            return nil
        case .waitingPermission:
            return allowWaiting
                ? nil
                : "The agent is waiting on a permission prompt or a question. Answer the question with answer_question, or the prompt in Crow."
        case .starting:
            return "The agent is still starting. Try again in a few seconds."
        case .usageLimited:
            // CROW-1541: Codex fails the turn again, or its rate-limit picker
            // takes the text and Enter switches the model.
            return "The agent is at its usage limit; text sent now would be lost. Try again after it resets (see usage_limit on get_session)."
        case .exited:
            return "The agent isn't running: its pane is at a shell. Relaunch it in Crow first."
        }
    }
}
