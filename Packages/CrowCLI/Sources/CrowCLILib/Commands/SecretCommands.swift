import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

// Local-only secret surfaces: the AI gateways and the web-access password
// (CROW-815). These reach the daemon over the Unix socket, which is local by
// construction; the same RPC methods are refused on the remote `/rpc` WebSocket
// by `RPCWebSocketHandler.localOnlyDenial`. The web Settings UI drives the
// equivalent HTTP routes in `SecretRoutes`.

/// Which gateway a `crow gateway` subcommand addresses: the Manager's, or one
/// workspace's. Shared by get/set/clear so the selector behaves identically.
public struct GatewayTargetOptions: ParsableArguments {
    @Flag(name: .long, help: "Target the Manager AI gateway")
    public var manager: Bool = false

    @Option(name: .long, help: "Target a workspace's AI gateway (workspace name or UUID)")
    public var workspace: String?

    public init() {}

    /// Called explicitly from each subcommand's `validate()` rather than relying
    /// on option-group validation, so the check runs at a predictable point.
    public func validateTarget() throws {
        switch (manager, workspace) {
        case (true, .some):
            throw ValidationError("--manager and --workspace are mutually exclusive.")
        case (false, nil):
            throw ValidationError("Exactly one of --manager or --workspace is required.")
        case (false, .some(let workspace)):
            guard !workspace.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ValidationError("--workspace must not be blank.")
            }
        case (true, nil):
            break
        }
    }

    /// The target selector as RPC params.
    public var params: [String: JSONValue] {
        if let workspace { return ["workspace": .string(workspace)] }
        return ["target": .string("manager")]
    }
}

/// Parent command for AI gateway management: `crow gateway <subcommand>`.
///
/// A gateway is a base URL plus the auth headers sent with it; agents launched
/// into the workspace (or the Manager) inherit them as `ANTHROPIC_BASE_URL` /
/// `ANTHROPIC_CUSTOM_HEADERS`. Header values may be `op://…` 1Password
/// references, resolved at launch so the secret never rests in `config.json`.
///
/// Local-only: these run over the Unix socket and are refused for remote web
/// clients, because the headers are credentials.
public struct Gateway: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "gateway",
        abstract: "Manage AI gateways (local-only)",
        subcommands: [GatewayGet.self, GatewaySet.self, GatewayClear.self, GatewayMachineKey.self]
    )

    public init() {}
}

public struct GatewayGet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Show a gateway's base URL and header names",
        discussion: """
        Header values are blanked by default so the output is safe to share. \
        Pass --reveal to print the stored values (which may be op:// references \
        rather than the secrets themselves).
        """
    )

    @OptionGroup public var target: GatewayTargetOptions

    @Flag(name: .long, help: "Print header values instead of blanking them")
    public var reveal: Bool = false

    public init() {}

    public func validate() throws {
        try target.validateTarget()
    }

    public func run() throws {
        var params = target.params
        params["reveal"] = .bool(reveal)
        printJSON(try rpc("gateway-get", params: params))
    }
}

public struct GatewaySet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set a gateway's base URL and headers",
        discussion: """
        Replaces the whole gateway: --base-url and at least one --header are \
        both required (a gateway needs both, or neither). A --header with a \
        blank value keeps the secret already stored under that name, so the base \
        URL can be changed without restating credentials:

          crow gateway set --manager --base-url https://gw.example.com --header "X-Api-Key:"

        Header values may be op:// 1Password references, resolved at agent \
        launch so the secret never rests in config.json.

        --codex-upstream opts Codex launches into the same gateway (CROW-1407). \
        The gateway must carry an x-citadel-api-key header; Codex keeps its own \
        sign-in and sends the key as X-Corveil-Key. `auto` picks chatgpt_codex or \
        openai_api from how Codex is signed in; `off` stops routing Codex. \
        Omitted, the stored setting is kept (Codex is not routed by default):

          crow gateway set --workspace corveil --base-url https://corveil.io \\
            --header "x-citadel-api-key:" --codex-upstream auto
        """
    )

    @OptionGroup public var target: GatewayTargetOptions

    @Option(name: .customLong("base-url"), help: "Gateway base URL")
    public var baseURL: String

    @Option(name: .long, parsing: .singleValue, help: "Header as 'Name: Value' (repeatable)")
    public var header: [String] = []

    @Option(
        name: .customLong("codex-upstream"),
        help: "Route Codex through this gateway: auto | chatgpt_codex | openai_api | off (omit to keep)")
    public var codexUpstream: String?

    /// `CodexUpstream`'s raw values plus `off`. The daemon re-validates.
    static let codexUpstreamValues: Set<String> = ["auto", "chatgpt_codex", "openai_api", "off"]

    public init() {}

    public func validate() throws {
        try target.validateTarget()
        guard !baseURL.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ValidationError("--base-url must not be blank. Use `crow gateway clear` to remove a gateway.")
        }
        guard !header.isEmpty else {
            throw ValidationError("At least one --header is required (a gateway needs both a base URL and a header).")
        }
        try header.forEach(validateHeaderLine)
        if let codexUpstream, !Self.codexUpstreamValues.contains(codexUpstream) {
            throw ValidationError(
                "--codex-upstream must be one of: auto, chatgpt_codex, openai_api, off (got '\(codexUpstream)')")
        }
    }

    public func run() throws {
        var params = target.params
        params["base_url"] = .string(baseURL)
        params["header_lines"] = .array(header.map { .string($0) })
        if let codexUpstream { params["codex_upstream"] = .string(codexUpstream) }
        printJSON(try rpc("gateway-set", params: params))
    }
}

public struct GatewayClear: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Remove a gateway"
    )

    @OptionGroup public var target: GatewayTargetOptions

    public init() {}

    public func validate() throws {
        try target.validateTarget()
    }

    public func run() throws {
        var params = target.params
        params["clear"] = .bool(true)
        printJSON(try rpc("gateway-set", params: params))
    }
}

/// Parent command for a workspace's Corveil machine key (ADR 0057):
/// `crow gateway machine-key <subcommand>`. There is no `get`: `crow gateway
/// get` says whether one is set, and nothing prints the key.
public struct GatewayMachineKey: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "machine-key",
        abstract: "Manage the Corveil key a workspace's dispatch uses (local-only)",
        discussion: """
        A machine key may only list, claim, complete and send its owner's own \
        Crow sessions. With one set, crowd sends it on the dispatch calls in \
        place of the gateway key, and it never reaches an agent. Without one, \
        dispatch uses the gateway key. `crow gateway get` says whether one is \
        set; no command prints it.
        """,
        subcommands: [GatewayMachineKeySet.self, GatewayMachineKeyConfirmOrg.self, GatewayMachineKeyClear.self]
    )

    public init() {}
}

/// The workspaces a `crow gateway machine-key` call changes.
public struct MachineKeyWorkspaces: ParsableArguments {
    @Option(name: .long, parsing: .singleValue, help: "Workspace name or UUID (repeatable)")
    public var workspace: [String] = []

    public init() {}

    public func validateWorkspaces() throws {
        guard !workspace.isEmpty else { throw ValidationError("At least one --workspace is required.") }
        guard workspace.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            throw ValidationError("--workspace must not be blank.")
        }
    }

    public var params: [String: JSONValue] { ["workspaces": .array(workspace.map { .string($0) })] }
}

public struct GatewayMachineKeySet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set or replace a workspace's machine key",
        discussion: """
        Prompts with echo off. For scripts, pipe the key and pass --stdin. Or \
        keep the key in 1Password and store only its reference, so the key never \
        rests in config.json:

          crow gateway machine-key set --workspace Acme --op-reference "op://Private/Crow machine key/credential"

        There is no flag for the key itself on purpose: a key in argv is visible \
        in shell history and to local `ps`. One key serves every workspace of \
        the same Corveil org: repeat --workspace. For a gateway that Connect \
        didn't make, dispatch then waits for `confirm-org`.
        """
    )

    @OptionGroup public var target: MachineKeyWorkspaces

    @Flag(name: .long, help: "Read the key from stdin instead of prompting")
    public var stdin: Bool = false

    @Option(name: .customLong("op-reference"), help: "Store an op:// 1Password reference instead of the key")
    public var opReference: String?

    public init() {}

    public func validate() throws {
        try target.validateWorkspaces()
        guard let opReference else { return }
        guard !stdin else { throw ValidationError("--stdin and --op-reference are mutually exclusive.") }
        // Never echo the value: it may be the key itself.
        guard CorveilMachineKey.isReference(opReference) else {
            throw ValidationError("--op-reference takes an op:// reference. Give the key itself at the prompt or with --stdin.")
        }
    }

    public func run() throws {
        let key: String
        if let opReference {
            key = opReference
        } else if stdin {
            key = readLine(strippingNewline: true) ?? ""
        } else {
            key = try SecretArgs.prompted("Corveil machine key: ")
        }
        if let problem = CorveilMachineKey.storageProblem(key) { throw ValidationError("Nothing was saved: \(problem).") }
        var params = target.params
        params["key"] = .string(key.trimmingCharacters(in: .whitespacesAndNewlines))
        printJSON(try rpc("gateway-machine-key-set", params: params))
    }
}

public struct GatewayMachineKeyConfirmOrg: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "confirm-org",
        abstract: "Say which Corveil org a workspace's gateway belongs to, so its machine key can be used",
        discussion: """
        Only for a gateway that Connect didn't make: Corveil won't tell Crow \
        which org its key belongs to, and work from one org must never run in \
        another's workspace. Until you confirm it, dispatch takes and sends \
        nothing there. `crow machine doctor --workspace NAME` shows the machine \
        key's org. Confirm it only if the workspace's own gateway key is from \
        that org too. A machine key from any other org is refused. Changing the \
        gateway's key or address means confirming again.
        """
    )

    @OptionGroup public var target: MachineKeyWorkspaces

    @Option(name: .long, help: "The id of the org the workspace's gateway key belongs to (a UUID)")
    public var org: String

    public init() {}

    public func validate() throws {
        try target.validateWorkspaces()
        guard CorveilMachineKey.orgID(org) != nil else {
            throw ValidationError("--org takes the org's id (a UUID), not its name.")
        }
    }

    public func run() throws {
        var params = target.params
        params["org"] = .string(org)
        printJSON(try rpc("gateway-machine-key-set", params: params))
    }
}

public struct GatewayMachineKeyClear: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Remove a workspace's machine key; dispatch uses the gateway key again",
        discussion: """
        This doesn't revoke the key: do that in Corveil, also when a Mac is lost.
        """
    )

    @OptionGroup public var target: MachineKeyWorkspaces

    public init() {}

    public func validate() throws { try target.validateWorkspaces() }

    public func run() throws {
        var params = target.params
        params["clear"] = .bool(true)
        printJSON(try rpc("gateway-machine-key-set", params: params))
    }
}

/// Parent command for the web-access password: `crow web-password <subcommand>`.
///
/// The password gates the daemon's web UI for non-loopback clients. It is stored
/// as a PBKDF2-HMAC-SHA256 hash; the plaintext is never persisted and never
/// travels over anything but the local Unix socket.
public struct WebPassword: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "web-password",
        abstract: "Manage the web-access password (local-only)",
        subcommands: [WebPasswordStatus.self, WebPasswordSet.self, WebPasswordClear.self]
    )

    public init() {}
}

public struct WebPasswordStatus: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Report whether a web-access password is set"
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("web-password-get"))
    }
}

public struct WebPasswordSet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set or change the web-access password",
        discussion: """
        Prompts twice with echo off. For scripts, pipe the password and pass \
        --stdin:

          printf '%s' "$PW" | crow web-password set --stdin

        There is no --password flag on purpose — a plaintext password in argv is \
        visible in shell history and to local `ps`. Changing the password does \
        not require the old one; the local-only gate is the control.
        """
    )

    @Flag(name: .long, help: "Read the password from stdin instead of prompting")
    public var stdin: Bool = false

    public init() {}

    public func run() throws {
        let password = try SecretArgs.readPassword(useStdin: stdin)
        printJSON(try rpc("web-password-set", params: ["password": .string(password)]))
    }
}

public struct WebPasswordClear: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Remove the web-access password",
        discussion: """
        With no password set, remote web access is off: crowd refuses every \
        new web request that doesn't come from the machine it runs on. A \
        remote tab that is already connected keeps its connection until it \
        drops; restart crowd to end it now. Set a password again to turn remote \
        access back on.
        """
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("web-password-set", params: ["clear": .bool(true)]))
    }
}
