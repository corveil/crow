import Foundation

/// A capability an MCP caller may exercise (CROW-1004).
///
/// Deliberately coarse and deliberately short. Four scopes read: sessions, the
/// ticket/review boards, the Scratch list, and what agents said and did
/// (`transcripts:read`, CROW-1559). Five scopes write: `todos:write`, which
/// adds a Scratch item and nothing else (CROW-1491); `sessions:prompt`, which
/// types into an agent that is already running (CROW-1562); `sessions:status`,
/// which moves a session along the board (CROW-1564); `sessions:spawn`,
/// which starts a new agent (CROW-1563); and `sessions:merge`, which sets who
/// merges a session's PR, each under its ADR 0019 amendment.
/// There is no `sessions:write`, no `todos:dispatch` and no
/// `admin` — not "not yet implemented" but *not defined*, so a token cannot name
/// a capability the server might later grow into. Adding a scope, and above all
/// a write scope, is a decision someone has to make in this file.
///
/// The raw values are the wire form: they appear in `config.json`, in
/// `crow mcp token mint --scope`, and in the Settings UI, so they are part of the
/// public contract and must not be renamed.
public enum MCPScope: String, Codable, Sendable, Equatable, CaseIterable, Comparable {
    /// Read sessions and their derived state: the board summary, the session
    /// list, one session, and the stuck-session join.
    ///
    /// Also the decision pages sessions published (`list_pages`, `get_page`,
    /// #1716), and that is **content**, not only metadata: each item's text as
    /// Claude wrote it on the page (summary, recommendation, risk, evidence) and
    /// the decision and free-text note a viewer left on it. #1716 put it here
    /// rather than behind a scope of its own, and the consent page says so
    /// (`MCPOAuthConsentPage.describe`, in CrowIPC). Unlike ``transcriptsRead``, every
    /// token and grant that already held `sessions:read` gained it with that
    /// release. It is bounded the way a transcript isn't: no host paths, capped
    /// strings, and only the contract's fields.
    case sessionsRead = "sessions:read"
    /// Read the ticket and review boards.
    case boardRead = "board:read"
    /// Read the durable pre-ticket Scratch list (CROW-1231).
    case todosRead = "todos:read"
    /// Add an item to the Scratch list (CROW-1491). Capture only: no editing,
    /// dropping, or starting Explore/Ticket/Work on an item. The worst a holder
    /// can do is leave junk items the operator drops, which is why this is the
    /// one write MCP carries.
    case todosWrite = "todos:write"
    /// Read what a session's agent said and did: its recent transcript events,
    /// the last prompt, the running tool and any open question (CROW-1559).
    ///
    /// Separate from `sessions:read` on purpose. Session metadata is names,
    /// states and timestamps; a transcript holds file contents, command output
    /// and pasted text (#1484). A grant someone approved for metadata must not
    /// silently widen to content, so nothing implies this scope, the consent
    /// page never pre-ticks it (``requiresExplicitConsent``), and existing
    /// tokens and grants never gain it.
    case transcriptsRead = "transcripts:read"
    /// Type text into a session's running agent: `send_prompt` and
    /// `answer_question` (CROW-1562, ADR 0019 "session writes over MCP").
    ///
    /// The most dangerous scope MCP carries: the agent runs with dev-root
    /// permissions, so one prompt from a holder can do anything the operator's
    /// shell can. It is never pre-ticked on the consent page, a minted token
    /// carrying it must expire (``requiresExpiry``), and `crow mcp serve`
    /// serves it only when named (``servedByDefaultOverStdio``). Every call
    /// also goes through crowd's MCP write guard: an audit line, a remote
    /// marker on the text, a per-grant rate limit, the session's MCP opt-out,
    /// and a check that the agent owns its pane. On an SDK session it also
    /// approves or declines one tool call at a time and stops a turn
    /// (`approve_request`, `interrupt_session`; crow#1623, ADR 0019's
    /// amendment for it).
    case sessionsPrompt = "sessions:prompt"
    /// Move a work session between `active`, `paused` and `inReview`:
    /// `set_session_status` (CROW-1564, ADR 0019 "session writes over MCP").
    ///
    /// Board state, not an agent: no text reaches one, so it is the same risk
    /// class as capture. Still a write the consent page never ticks, and its own
    /// scope, so a grant meant for tidying the board never also prompts. Two
    /// side effects keep it from being "board state only": `inReview` with
    /// `move_ticket` also moves the ticket on GitHub, GitLab or Jira, and the
    /// tool refuses `completed` and `archived`, which schedule a deletion the
    /// retention reaper can't undo. Served by `crow mcp serve` by default and
    /// mintable without expiry; not rate limited, but every call is audited.
    /// `retry_auto_merge` (CROW-1793) shares it: it clears the auto-merge
    /// watcher's latches on a PR already labeled `crow:merge` and re-runs the
    /// watcher's own gates, so it can lead to a merge the label already asked for.
    case sessionsStatus = "sessions:status"
    /// Start new agents: `create_manager`, `start_work` and `start_review`
    /// (CROW-1563, ADR 0019 "session writes over MCP"), and `explore_todo` and
    /// `ticket_todo` on a Scratch item (#1496, that amendment's decision 4(b)).
    ///
    /// As dangerous as ``sessionsPrompt``, and it also creates sessions the
    /// operator didn't start: a new Manager briefed by the caller, a work
    /// session on an issue, or a review of a pull request. So it carries the
    /// same credential rules (never pre-ticked, ``requiresExpiry``, not served
    /// by default over stdio), and crowd's MCP write guard rate limits it
    /// harder, marks and logs the caller's prompt, and takes only issue and
    /// pull request URLs a configured workspace already tracks.
    case sessionsSpawn = "sessions:spawn"
    /// Set who merges a session's PR, Ship, Ask me or Hold: `set_merge_setting`
    /// (ADR 0019 "the merge setting over MCP").
    ///
    /// Its own scope because Ship can end in a merge, which can't be undone.
    /// `sessions:status` stays the scope for tidying the board, and a grant
    /// approved for that never gains this. Crow's merge gate still decides
    /// whether a Ship PR merges. It follows the credential rules of the scopes
    /// that reach an agent (never pre-ticked, ``requiresExpiry``, not served by
    /// default over stdio), and has a rate limit and an audit line.
    case sessionsMerge = "sessions:merge"

    /// Whether holding this scope lets a caller change Crow. The consent page
    /// never pre-ticks a write scope, and `MCPLedgerExportTests` requires a write
    /// method to be exported at a write scope and a read at a read scope.
    public var isWrite: Bool {
        switch self {
        case .sessionsRead, .boardRead, .todosRead, .transcriptsRead: false
        case .todosWrite, .sessionsPrompt, .sessionsStatus, .sessionsSpawn, .sessionsMerge: true
        }
    }

    /// Whether a token carrying this scope must expire: `crow mcp token mint
    /// --no-expiry` (and the Settings "Never expires" choice) refuse it. True
    /// for the scopes that reach an agent (ADR 0019, CROW-1561 decision 1) and
    /// for the one that can lead to a merge. A minted token is a string pasted
    /// into another service; one that can do either gets the expiry an OAuth
    /// grant already has.
    public var requiresExpiry: Bool {
        self == .sessionsPrompt || self == .sessionsSpawn || self == .sessionsMerge
    }

    /// Whether `crow mcp serve` serves this scope when no `--scope` is given.
    /// False for the scopes that must expire (ADR 0019, CROW-1561 decision
    /// 2): a stdio client is an LLM application that may be reading untrusted
    /// mail or web pages when it decides to call a tool, so the default is what
    /// a casually configured client gets, and naming the scope costs one flag.
    public var servedByDefaultOverStdio: Bool {
        !requiresExpiry
    }

    /// What `crow mcp serve` serves with no `--scope`.
    public static var stdioDefault: Set<MCPScope> {
        Set(allCases.filter(\.servedByDefaultOverStdio))
    }

    /// Whether the operator has to tick this scope themselves on the OAuth
    /// consent page. True for every write scope and for `transcripts:read`,
    /// which reads content rather than metadata: a client that asks for every
    /// scope it knows should not get either because the operator skimmed the
    /// page and pressed Approve.
    public var requiresExplicitConsent: Bool {
        isWrite || self == .transcriptsRead
    }

    /// Sorted output everywhere (token listings, `tools/list` order, error text)
    /// so the same inputs always render the same bytes.
    public static func < (lhs: MCPScope, rhs: MCPScope) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Parse a scope from user input, rejecting anything unknown.
    ///
    /// Returns `nil` rather than defaulting: silently dropping an unrecognized
    /// scope would mint a token narrower than the operator asked for, and they'd
    /// find out when a tool went missing rather than at mint time.
    public static func parse(_ raw: String) -> MCPScope? {
        MCPScope(rawValue: raw.trimmingCharacters(in: .whitespaces))
    }

    /// Every scope, as a set. Not what `crow mcp serve` serves by default:
    /// that is ``stdioDefault``.
    public static var all: Set<MCPScope> { Set(allCases) }
}

/// A minted MCP bearer token, as persisted in `AppConfig.mcpTokens` (CROW-1004).
///
/// Stores a **hash**, never the token. The plaintext is returned exactly once by
/// `mcp-token-mint` and is unrecoverable afterwards, which is why `prefix` exists:
/// it is the first few characters of the token body, enough for a human to tell
/// two tokens apart in `crow mcp token list` without the secret being present.
///
/// ### Why SHA-256 and not PBKDF2 like `WebAuthConfig`
///
/// `webAuth` hashes a **human-chosen password**, which has little entropy, so it
/// needs a deliberately slow KDF (210 000 PBKDF2 iterations) to make offline
/// guessing expensive. An MCP token is 32 bytes from a CSPRNG that *we* generate:
/// guessing it is 2²⁵⁶ work regardless of how the hash is computed, so iteration
/// count buys nothing. It would, however, cost something — a web password is
/// verified once per login, but a token is verified on **every MCP request**, and
/// 210 000 iterations per call is a self-inflicted denial of service. Same
/// reasoning as a GitHub personal access token. Verification is still
/// constant-time.
///
/// No salt, for the same reason: a salt defeats precomputation against low-entropy
/// inputs, and there is nothing to precompute against a 256-bit random secret.
///
/// `lastUsedAt` is deliberately absent. Persisting it would mean a `config.json`
/// write — under `withConfigLock`, rewriting the whole file — on every MCP request.
public struct MCPTokenRecord: Codable, Sendable, Equatable, Identifiable {
    /// Stable handle, minted server-side. The address for `mcp-token-revoke`.
    public var id: UUID
    /// Operator-supplied label, e.g. `"grok-bot"`. Not unique — revoke by `id`
    /// when two tokens share a name.
    public var name: String
    /// First 8 characters of the token body, for display. Not a secret: 8 base64
    /// characters is 48 bits, far too little to reconstruct the remaining 208.
    public var prefix: String
    /// Base64 SHA-256 of the full token string, including the `crow_mcp_` prefix.
    public var hashB64: String
    /// Granted capabilities. An empty array grants nothing, which is why minting
    /// requires at least one.
    public var scopes: [MCPScope]
    public var createdAt: Date
    /// When the token stops working. `nil` means never — reachable only by typing
    /// `--no-expiry`, since the ticket's position is that an off-box token should
    /// expire and a default of "never" makes that rest on the operator remembering.
    public var expiresAt: Date?
    /// The OAuth grant this token was issued under (CROW-1465), or `nil` for a
    /// token minted by `crow mcp token mint`. An OAuth access token is an ordinary
    /// record in every other respect — hashed, scoped, expiring (about an hour) —
    /// so `/mcp` validates both kinds with the same code. Revoking the grant
    /// removes every record that carries its id.
    public var grantID: UUID?

    public init(
        id: UUID = UUID(),
        name: String,
        prefix: String,
        hashB64: String,
        scopes: [MCPScope],
        createdAt: Date = Date(),
        expiresAt: Date?,
        grantID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.prefix = prefix
        self.hashB64 = hashB64
        self.scopes = scopes
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.grantID = grantID
    }

    /// Tolerant decode, matching `WebAuthConfig`: a partially-written record must
    /// not trap the whole config load. An unknown scope string is **dropped**
    /// rather than failing the decode — a config written by a newer Crow that
    /// knows a scope this build doesn't should degrade to fewer capabilities, not
    /// to an undecodable `config.json` that the next write would replace wholesale.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        prefix = try c.decodeIfPresent(String.self, forKey: .prefix) ?? ""
        hashB64 = try c.decodeIfPresent(String.self, forKey: .hashB64) ?? ""
        let rawScopes = try c.decodeIfPresent([String].self, forKey: .scopes) ?? []
        scopes = rawScopes.compactMap(MCPScope.parse)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        grantID = try c.decodeIfPresent(UUID.self, forKey: .grantID)
    }

    enum CodingKeys: String, CodingKey {
        case id, name, prefix, hashB64, scopes, createdAt, expiresAt, grantID
    }

    /// Whether this record has passed its expiry. A `nil` expiry never does.
    public func isExpired(now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }

    /// The capabilities this token confers right now: none once expired, and none
    /// if the stored hash is empty (a truncated record must never authorize).
    public func grantedScopes(now: Date = Date()) -> Set<MCPScope> {
        guard !hashB64.isEmpty, !isExpired(now: now) else { return [] }
        return Set(scopes)
    }
}
