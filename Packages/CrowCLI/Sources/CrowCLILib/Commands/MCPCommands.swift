import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

/// The `crow mcp` verb family (CROW-1004).
///
/// Three jobs under one noun, because both are "MCP" to the person typing:
///
/// - `crow mcp serve` is the **local transport**. It bridges stdin/stdout to the
///   daemon's 0600 Unix socket, so a local client (Cowork, Claude Desktop) speaks
///   MCP without a token — machine locality is the trust boundary, exactly as it is
///   for every other `crow` verb (ADR 0002).
/// - `crow mcp connect` and `crow mcp public-url …` say **where** a client should
///   connect (CROW-1705): every case, local and remote, with what each still needs.
/// - `crow mcp token …` manages the **remote** credential: bearer tokens for
///   `POST /mcp`, which an off-box client (a Grok bot) must present. Those RPCs are
///   local-only on `/rpc` (``RPCWebSocketHandler.localOnlyDenial``), so this CLI is
///   the only way to mint one — the browser reaches the same surface through
///   `SecretRoutes`.
public struct MCP: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve Crow over MCP, and manage the tokens remote clients use",
        subcommands: [MCPServe.self, MCPConnect.self, MCPPublicURL.self, MCPToken.self]
    )

    public init() {}
}

// MARK: - serve

/// `crow mcp serve` — the stdio transport.
public struct MCPServe: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Serve the MCP surface over stdio (for a local client)",
        discussion: """
        Speaks MCP on stdin/stdout and forwards each tool call to the running \
        `crowd` over its Unix socket. Point a local MCP client at it:

          {"mcpServers": {"crow": {"command": "crow", "args": ["mcp", "serve"]}}}

        No token is needed. The socket is 0600 and reachable only from this \
        machine, so a caller that can run this command could already run every \
        other `crow` verb — a token would gate nothing. Remote clients use \
        `POST /mcp` with a token from `crow mcp token mint` instead.

        The surface is identical either way: eleven read tools over twelve \
        read RPCs, plus fourteen writes. list_pages and get_page \
        (sessions:read) list the decision pages and what waits on each. \
        add_todo (todos:write) adds a Scratch item and nothing else. \
        set_session_status (sessions:status) sets a work session to active, \
        paused or inReview, and can move its ticket to In Review; it refuses \
        completed, archived and Manager sessions. retry_auto_merge \
        (sessions:status) has the auto-merge watcher look again at a stuck PR. \
        set_merge_setting (sessions:merge) sets a session's PR to Ship, Ask me \
        or Hold, as `crow set-autonomy` does. \
        send_prompt, answer_question, approve_request and interrupt_session \
        (sessions:prompt) reach a running session's agent, behind crowd's MCP \
        write guards: a [via MCP: …] marker on the text, a crowd.log audit \
        line, the session's MCP opt-out (`crow set-mcp-writes-blocked`), and \
        an agent-in-pane check (an attached runner for an SDK session). \
        create_manager, start_work, start_review, explore_todo and ticket_todo \
        (sessions:spawn) start a new agent, behind the same guards. start_work \
        and start_review also have a URL rule: only issues and pull requests \
        in repositories a workspace tracks. explore_todo and ticket_todo take \
        a Scratch item's id and open a Manager on it. spawn_child \
        (sessions:spawn) starts a work session with no ticket that owns one PR. \
        get_session_activity reads agent transcripts and needs \
        transcripts:read, which no other scope implies. This command cannot \
        delete, complete or archive sessions, or touch config.

        sessions:prompt, sessions:spawn and sessions:merge are not served by default: a stdio \
        client is an LLM application that may be reading untrusted mail or web \
        pages when it decides to call a tool. Name them with --scope to serve \
        them.

        Unlike every other `crow` verb, stdout here carries framed JSON-RPC rather \
        than one JSON object — it is a transport, not a query. Diagnostics go to \
        stderr.
        """
    )

    @Option(
        name: .long,
        help: """
        Serve the tools of these scopes (repeatable). Defaults to \
        \(MCPScope.stdioDefault.map(\.rawValue).sorted().joined(separator: ", ")). \
        Served only when named: \
        \(MCPScope.allCases.filter { !$0.servedByDefaultOverStdio }.map(\.rawValue).sorted().joined(separator: ", ")).
        """)
    public var scope: [String] = []

    public init() {}

    public func validate() throws {
        guard !scope.isEmpty else { return }
        if case .failure(let error) = MCPTokenWire.parseScopes(scope) {
            throw ValidationError(error.message)
        }
    }

    public func run() throws {
        let scopes: Set<MCPScope>
        if scope.isEmpty {
            // Not every scope: the ones that reach an agent are served only
            // when named (ADR 0019, CROW-1561 decision 2).
            scopes = MCPScope.stdioDefault
        } else {
            // `validate()` already rejected anything unknown.
            scopes = Set((try? MCPTokenWire.parseScopes(scope).get()) ?? [])
        }
        let server = MCPServer(serverVersion: CLIVersion.version)
        // Run inside a Crow session, this server's caller is that session
        // (crow#1820): a spawn tool records it as the new session's parent.
        // From this process's environment, never from a tool argument.
        let caller = MCPCaller.stdio(
            session: SessionLineage.callerID(ProcessInfo.processInfo.environment["CROW_SESSION_ID"]))

        // One JSON object per line, both directions. `readLine` is line-buffered on
        // the client side by every MCP stdio implementation, and a JSON object never
        // contains a bare newline once encoded, so line framing is unambiguous.
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            let outcome = runBlocking {
                await server.handle(Data(trimmed.utf8), scopes: scopes, caller: caller) { method, params in
                    // The daemon call is synchronous (a Unix-socket round trip), so
                    // it is hopped off the cooperative pool. Requests are handled
                    // one at a time here by design: an MCP stdio client sends the
                    // next request after the previous reply, and serializing keeps
                    // the socket usage trivially correct.
                    try rpc(method, params: params, timeoutSeconds: MCPServe.timeoutSeconds(for: method))
                }
            }
            // A notification produces no bytes; anything else is one line out.
            guard let data = outcome.responseData else { continue }
            // `FileHandle.write` rather than `print` + `fflush(stdout)`.
            //
            // Flushing is not optional here: stdout to a pipe — which is exactly what
            // an MCP client gives us — is block-buffered, so a `print`ed reply would
            // sit in the buffer while the client waited for it. But `fflush(stdout)`
            // does not compile on Linux: Glibc declares `stdout` as a `var`, so Swift
            // 6 rejects it as shared mutable state (Darwin's declaration differs,
            // which is why this built locally and only the Linux lane caught it).
            //
            // `FileHandle` writes go straight to `write(2)` with no userspace buffer,
            // so the flush problem disappears rather than being worked around. Same
            // approach as `warn()` uses for stderr.
            var framed = data
            framed.append(0x0A)
            FileHandle.standardOutput.write(framed)
        }
    }

    /// Bridge from this synchronous `run()` to the async server core.
    ///
    /// `ParsableCommand.run()` is synchronous and the MCP core is `async`, so each
    /// message is run to completion on a semaphore. That is the right shape here
    /// rather than a wart: stdio MCP is strictly request/response, one at a time.
    private func runBlocking(_ work: @escaping @Sendable () async -> MCPOutcome) -> MCPOutcome {
        let semaphore = DispatchSemaphore(value: 0)
        let box = OutcomeBox()
        Task {
            box.value = await work()
            semaphore.signal()
        }
        semaphore.wait()
        return box.value ?? .accepted
    }

    private final class OutcomeBox: @unchecked Sendable {
        var value: MCPOutcome?
    }

    /// The deadline for one daemon call. The spawn verbs can wait on a new
    /// SDK Manager's runner (crow#1634), so they get their CLI verbs' own
    /// deadlines; everything else keeps the default.
    static func timeoutSeconds(for method: String) -> Int {
        switch method {
        case "create-manager": createManagerTimeout
        case "todo-explore", "todo-ticket": 90
        case "todo-work", "todo-talk": 60
        default: 30
        }
    }
}

// MARK: - connect

/// `crow mcp connect` — where an MCP client should connect (CROW-1705).
public struct MCPConnect: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Show how to connect an MCP client: URLs, config snippets and setup prompts",
        discussion: """
        Prints one JSON object. `cases` has one entry per way to connect, each \
        with `ready` and `missing` (`token`, `public_url`, `web_password`):

          local_stdio       a client on this machine that can launch a command:
                            `crow mcp serve`, no URL and no token
          local_http        a client on this machine over HTTP:
                            http://127.0.0.1:<port>/mcp, with the port crowd bound
          remote_token      a client on another device: <base>/mcp plus an
                            Authorization: Bearer <token> header
          claude_connector  Claude web, Desktop or mobile: <base>/mcp over OAuth

        <base> comes from `crow mcp public-url set` (`base_source: "setting"`), \
        else the last origin seen through a trusted proxy such as tailscale \
        serve or ngrok (`"seen"`, kept in memory until crowd restarts), else \
        the address `crow tailscale on` set up (`"tailscale"`), else a \
        placeholder (`"placeholder"`). The connector can't use a \
        `"tailscale"` address, which only your tailnet reaches.

        Each case carries a copyable `snippet` and, except the connector, a \
        `prompt` to paste into a coding agent. Settings → Web access shows the \
        same thing.

          crow mcp connect | jq '.cases[] | select(.id=="local_http") | .url'
          crow mcp connect | jq -r '.cases[] | select(.id=="local_stdio") | .prompt'
        """
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("mcp-connect-get"))
    }
}

// MARK: - public-url

/// `crow mcp public-url set|clear` — the address Crow is reached at from off
/// this machine (CROW-1705).
public struct MCPPublicURL: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "public-url",
        abstract: "Set or clear the public URL remote MCP clients use",
        discussion: """
        The https origin your proxy serves Crow at, such as \
        https://crow.example.ts.net. `crow mcp connect` and Settings → Web \
        access build the remote MCP URLs from it. Read it back with \
        `crow mcp connect | jq .public_url`.
        """,
        subcommands: [MCPPublicURLSet.self, MCPPublicURLClear.self]
    )

    public init() {}
}

public struct MCPPublicURLSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set the public URL (an https origin, no path)",
        discussion: """
          crow mcp public-url set https://crow.example.ts.net
          crow mcp public-url set https://crow.example.ts.net:8443

        Must be https, with no path, query or fragment: Crow appends /mcp \
        itself. A trailing slash and the default port 443 are dropped.
        """
    )

    @Argument(help: "The https origin, e.g. https://crow.example.ts.net")
    public var url: String

    public init() {}

    public func validate() throws {
        // crowd validates too (`mcp-public-url-set`); checking here gives the
        // message before a round trip.
        do {
            _ = try PublicURL.normalize(url)
        } catch let error as PublicURL.Invalid {
            throw ValidationError(error.message)
        }
    }

    public func run() throws {
        printJSON(try rpc("mcp-public-url-set", params: ["url": .string(url)]))
    }
}

public struct MCPPublicURLClear: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Clear the public URL"
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("mcp-public-url-set", params: ["clear": .bool(true)]))
    }
}

// MARK: - token

public struct MCPToken: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "token",
        abstract: "Mint, list and revoke MCP bearer tokens (local-only)",
        subcommands: [MCPTokenList.self, MCPTokenMint.self, MCPTokenRevoke.self]
    )

    public init() {}
}

public struct MCPTokenList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List MCP bearer tokens and OAuth grants (never the secrets themselves)",
        discussion: """
        `tokens` are the ones minted here. `grants` are apps connected with OAuth, \
        such as Claude's connectors (web, Desktop, mobile), each approved on the \
        consent page with the web password. A grant's access tokens rotate hourly \
        and are counted on the grant rather than listed.
        """
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("mcp-token-list"))
    }
}

public struct MCPTokenMint: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "mint",
        abstract: "Mint a scoped MCP bearer token",
        discussion: """
        Prints the token once. It is stored only as a SHA-256 hash, so it cannot \
        be recovered — losing it means minting another and revoking this one.

          crow mcp token mint --name grok-bot --scope board:read
          crow mcp token mint --name capture-bot --scope todos:read --scope todos:write

        todos:write lets the holder add Scratch items, and nothing else. \
        sessions:prompt lets the holder type prompts into running sessions' \
        agents, and sessions:spawn lets it start new ones; either way the \
        agent runs with your permissions, so a token carrying either must \
        expire, and --no-expiry refuses it. sessions:status lets the holder move \
        work sessions between active, paused and inReview, move a ticket to \
        In Review on its board, and retry a stuck auto-merge. sessions:merge lets \
        it set a session's PR to Ship, which can end in a merge, so it must \
        expire too. transcripts:read lets the holder read what \
        session agents said and did, which can include file contents and pasted \
        text; name it only for a client that needs it.

        Expiry defaults to 90 days. Pass --expires-in to choose another, or \
        --no-expiry for a token that never expires — which has to be typed, \
        because an off-box credential that never lapses is a decision, not a \
        default.
        """
    )

    @Option(name: .long, help: "A label for this token, e.g. \"grok-bot\"")
    public var name: String

    @Option(
        name: .long,
        help: """
        Capability to grant (repeatable). One of: \
        \(MCPScope.allCases.map(\.rawValue).sorted().joined(separator: ", ")).
        """)
    public var scope: [String] = []

    @Option(name: .long, help: "Lifetime — \(MCPTokenWire.durationHelp). Defaults to 90d.")
    public var expiresIn: String?

    @Flag(name: .long, help: "Mint a token that never expires (mutually exclusive with --expires-in)")
    public var noExpiry: Bool = false

    public init() {}

    public func validate() throws {
        if let problem = MCPTokenWire.validate(name: name) {
            throw ValidationError(problem)
        }
        if case .failure(let error) = MCPTokenWire.parseScopes(scope) {
            throw ValidationError(error.message)
        }
        if noExpiry, expiresIn != nil {
            throw ValidationError("--no-expiry and --expires-in are mutually exclusive")
        }
        // crowd refuses this too (`MCPTokenRPC.mint`); checking here gives the
        // message before a round trip.
        if noExpiry,
           let scope = ((try? MCPTokenWire.parseScopes(scope).get()) ?? []).sorted().first(where: \.requiresExpiry) {
            throw ValidationError(
                "\(scope.rawValue) can't be minted with --no-expiry: a token that reaches an agent must expire")
        }
        if let expiresIn, MCPTokenWire.parseDuration(expiresIn) == nil {
            throw ValidationError(
                "--expires-in must be \(MCPTokenWire.durationHelp) — got '\(expiresIn)'")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = [
            "name": .string(name.trimmingCharacters(in: .whitespaces)),
            "scopes": .array(scope.map { .string($0.trimmingCharacters(in: .whitespaces)) }),
        ]
        if noExpiry {
            params["no_expiry"] = .bool(true)
        } else if let expiresIn, let seconds = MCPTokenWire.parseDuration(expiresIn) {
            params["expires_in_seconds"] = .int(seconds)
        }
        printJSON(try rpc("mcp-token-mint", params: params))
    }
}

public struct MCPTokenRevoke: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "revoke",
        abstract: "Revoke an MCP bearer token or an OAuth grant",
        discussion: """
        Revoke by --id (from `crow mcp token list`), or by --name when only one \
        token or grant carries that name (a grant's name is its client name). An \
        ambiguous name is refused rather than guessed. Revoking a grant also \
        revokes every access token issued under it.
        """
    )

    @Option(name: .long, help: "Token or grant UUID, from `crow mcp token list`")
    public var id: String?

    @Option(name: .long, help: "Token name or grant client name, when it is unambiguous")
    public var name: String?

    public init() {}

    public func validate() throws {
        let hasID = !(id?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        let hasName = !(name?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        guard hasID != hasName else {
            throw ValidationError("exactly one of --id or --name is required")
        }
        if let id, hasID, UUID(uuidString: id.trimmingCharacters(in: .whitespaces)) == nil {
            throw ValidationError("--id must be a UUID (from `crow mcp token list`)")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = [:]
        if let id, !id.trimmingCharacters(in: .whitespaces).isEmpty {
            params["id"] = .string(id.trimmingCharacters(in: .whitespaces))
        }
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            params["name"] = .string(name.trimmingCharacters(in: .whitespaces))
        }
        printJSON(try rpc("mcp-token-revoke", params: params))
    }
}
