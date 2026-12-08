import Foundation

/// The pure rules behind Claude sign-in and account status for Agent SDK
/// sessions (crow#1616): which links Crow will show, which codes it will pass
/// on, how a plan reads, and whether an account counts as signed in.
///
/// Crow never reads, stores or sends a credential. Sign-in runs Claude Code's
/// own `claude auth login` unmodified and only passes the one-time code to its
/// stdin; status comes from `claude auth status --json` and the SDK's account
/// info. Everything here is a pure function of those outputs, so it is tested
/// without a process (`ClaudeAuthTests`).
public enum ClaudeAuth {
    // MARK: - Sign-in methods

    /// The three ways `claude auth login` signs in, as the Settings card offers them.
    public enum Method: String, CaseIterable, Sendable {
        case claudeai
        case console
        case sso

        public static let `default`: Method = .claudeai

        /// The flag `claude auth login` takes: `--claudeai`, `--console`, `--sso`.
        public var flag: String { "--" + rawValue }

        public var title: String {
            switch self {
            case .claudeai: "Claude subscription"
            case .console: "Anthropic Console"
            case .sso: "Single sign-on"
            }
        }

        public var detail: String {
            switch self {
            case .claudeai: "Use a Claude Pro, Max, Team, or Enterprise plan."
            case .console: "Use API usage billing from an Anthropic Console account."
            case .sso: "Use your organization's SSO."
            }
        }
    }

    /// Where the sign-in page sends the browser when it is done.
    ///
    /// - `server`: to Claude Code's own localhost callback, so no code is
    ///   needed. Only a browser on crowd's own machine can reach it.
    /// - `client`: to claude.ai's code page; the operator pastes the code.
    public enum Callback: String, Sendable {
        case server
        case client
    }

    // MARK: - Limits

    /// `claude auth status` and `claude auth logout`.
    public static let commandTimeout: Duration = .seconds(30)
    /// Stdout kept from any `claude auth` command or the probe.
    public static let outputCap = 64 * 1024
    public static let maxURLLength = 16_384
    public static let maxCodeLength = 4_096
    /// A sign-in flow that hasn't finished by then is stopped.
    public static let flowLifetime: Duration = .seconds(600)
    /// Between SIGTERM to a command's process group and SIGKILL.
    public static let killGrace: Duration = .seconds(3)
    /// How long an account status answer is reused.
    public static let statusCacheLifetime: TimeInterval = 60

    // MARK: - Messages (shown verbatim in the card)

    public static let stoppedBeforeLinkMessage = "Claude Code stopped before it showed a sign-in link."
    public static let badCodeMessage = "Paste the code that claude.ai shows, then try again."
    public static let codeAlreadySentMessage = "A code was already sent. Start sign-in again to retry."
    public static let loginFailedMessage = "Claude Code could not finish sign-in. Start sign-in again."
    public static let notSignedInAfterLoginMessage =
        "Claude Code did not report a signed-in account. Start sign-in again."
    public static let logoutFailedMessage = "Could not sign out of Claude Code."

    // MARK: - Links

    /// The hosts a sign-in link may point at: `claude.ai`, `claude.com` and
    /// `anthropic.com`, or a subdomain of one.
    public static func isSignInHost(_ host: String) -> Bool {
        let host = host.lowercased()
        for allowed in ["claude.ai", "claude.com", "anthropic.com"] {
            if host == allowed || host.hasSuffix("." + allowed) { return true }
        }
        return false
    }

    /// The link rule: the trimmed link when Crow will show it, else nil.
    ///
    /// Accepted only when, trimmed, it has no whitespace, is at most
    /// ``maxURLLength`` characters, parses as a URL with scheme `https`, has an
    /// empty username and password, and its host is an allowed sign-in host.
    public static func signInURL(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxURLLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }),
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              (components.user ?? "").isEmpty, (components.password ?? "").isEmpty,
              let host = components.host, !host.isEmpty, isSignInHost(host)
        else { return nil }
        return trimmed
    }

    /// A link `claude auth login` printed: a stdout line whose visible text,
    /// trimmed, starts with `https://` and passes the link rule.
    ///
    /// When its environment says the terminal supports hyperlinks (an
    /// inherited `TERM_PROGRAM` of iTerm or Ghostty, or `FORCE_HYPERLINK=1`),
    /// Claude Code wraps the link in an OSC 8 hyperlink, even behind a pipe.
    /// So the rule is applied to ``visibleText(_:)``: the hyperlink's own
    /// target is dropped, and only the text a terminal would show is checked.
    public static func printedLink(_ line: String) -> String? {
        let trimmed = visibleText(line).trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("https://") else { return nil }
        return signInURL(trimmed)
    }

    /// What a terminal would show for `line`. An OSC sequence (`ESC ]` up to
    /// BEL or `ESC \`, such as an OSC 8 hyperlink's target) and a CSI sequence
    /// (`ESC [` up to its final byte: colours, cursor moves) are removed whole,
    /// any other escape takes the one character after it, and every other
    /// control character is dropped. An unterminated sequence removes the rest
    /// of the line.
    public static func visibleText(_ line: String) -> String {
        let esc = Unicode.Scalar(UInt8(0x1B)), bel = Unicode.Scalar(UInt8(0x07))
        let backslash = Unicode.Scalar(UInt8(0x5C))
        let scalars = Array(line.unicodeScalars)
        var visible = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            if scalar == esc, i + 1 < scalars.count {
                var j = i + 2
                switch scalars[i + 1] {
                case "]":
                    while j < scalars.count, scalars[j] != bel,
                          !(scalars[j] == esc && j + 1 < scalars.count && scalars[j + 1] == backslash) {
                        j += 1
                    }
                    i = j >= scalars.count ? j : (scalars[j] == bel ? j + 1 : j + 2)
                case "[":
                    while j < scalars.count, !(0x40...0x7E).contains(scalars[j].value) { j += 1 }
                    i = j + 1
                default:
                    i += 2
                }
                continue
            }
            let value = scalar.value
            if (value < 0x20 && scalar != "\t") || (0x7F...0x9F).contains(value) {
                i += 1
                continue
            }
            visible.append(scalar)
            i += 1
        }
        return String(visible)
    }

    // MARK: - Codes

    /// The one-time code to pass to `claude auth login`, or nil when it isn't
    /// one (empty, longer than ``maxCodeLength``, or containing whitespace once
    /// trimmed). Never logged.
    public static func signInCode(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxCodeLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        else { return nil }
        return trimmed
    }

    // MARK: - `claude auth status --json`

    /// Signed in means exit 0 and `"loggedIn": true`. Anything else, including
    /// output that isn't JSON, reads as signed out.
    public static func authStatusSignedIn(exitCode: Int32, stdout: String) -> Bool {
        guard exitCode == 0,
              let data = stdout.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return (object["loggedIn"] as? Bool) == true
    }

    // MARK: - Plans

    /// Lowercased, with spaces, `_` and `-` removed.
    static func normalized(_ value: String) -> String {
        value.lowercased().filter { $0 != " " && $0 != "_" && $0 != "-" }
    }

    /// Each word (split on spaces, `_` and `-`) capitalised.
    static func titleCaseWords(_ value: String) -> String {
        value.split(whereSeparator: { $0 == " " || $0 == "_" || $0 == "-" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            .joined(separator: " ")
    }

    /// The plan a `subscriptionType` names: "Max", "Ultra", "Enterprise",
    /// "Team", "Pro", "Free", or the value's own words in title case.
    public static func subscriptionPlan(_ value: String) -> String {
        let key = normalized(value)
        switch key {
        case "claudemaxsubscription", "claudemax5xsubscription", "max", "maxplan", "max5":
            return "Max"
        case "claudemax20xsubscription", "max20":
            return "Ultra"
        default:
            break
        }
        for plan in ["enterprise", "team", "pro", "free"] where key == plan || key == "claude\(plan)subscription" {
            return plan.prefix(1).uppercased() + plan.dropFirst()
        }
        return titleCaseWords(value)
    }

    /// "Claude <plan> Subscription", without doubling a "Claude" the plan
    /// already starts with or a "Subscription" it already ends with.
    public static func subscriptionLabel(_ value: String) -> String {
        let plan = subscriptionPlan(value)
        let lower = plan.lowercased()
        let head = lower.hasPrefix("claude") ? "" : "Claude "
        let tail = lower.hasSuffix("subscription") ? "" : " Subscription"
        return head + plan + tail
    }

    // MARK: - Account info

    /// The SDK's account info for one account, as the sidecar's probe reports
    /// it. Every field may be missing.
    public struct AccountInfo: Sendable, Equatable {
        public var email: String?
        public var organization: String?
        public var subscriptionType: String?
        public var tokenSource: String?
        public var apiKeySource: String?
        public var apiProvider: String?

        public init(
            email: String? = nil, organization: String? = nil, subscriptionType: String? = nil,
            tokenSource: String? = nil, apiKeySource: String? = nil, apiProvider: String? = nil
        ) {
            self.email = email
            self.organization = organization
            self.subscriptionType = subscriptionType
            self.tokenSource = tokenSource
            self.apiKeySource = apiKeySource
            self.apiProvider = apiProvider
        }

        /// The probe's JSON object (snake_case keys). Non-string values read as missing.
        public init(json: [String: Any]) {
            func str(_ key: String) -> String? {
                guard let s = json[key] as? String else { return nil }
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            self.init(
                email: str("email"), organization: str("organization"),
                subscriptionType: str("subscription_type"), tokenSource: str("token_source"),
                apiKeySource: str("api_key_source"), apiProvider: str("api_provider"))
        }

        /// An API key is in use: `tokenSource` is `apiKey`, `anthropicApiKey`
        /// or `anthropicAuthToken`, or `apiKeySource` is set and not `none`.
        public var hasAPIKey: Bool {
            if let source = tokenSource,
               ["apikey", "anthropicapikey", "anthropicauthtoken"].contains(ClaudeAuth.normalized(source)) {
                return true
            }
            if let source = apiKeySource, ClaudeAuth.normalized(source) != "none" { return true }
            return false
        }

        /// The signed-in rule for the probe's account. An `apiProvider` other
        /// than `firstParty` always counts as signed in (auth is external).
        /// Otherwise only no token (`tokenSource` `none`, or missing), with no
        /// API key, no email and no plan, reads as signed out: an API key can
        /// work with `tokenSource: "none"`.
        public var signedIn: Bool {
            if let provider = apiProvider, provider != "firstParty" { return true }
            let noToken = tokenSource == nil || ClaudeAuth.normalized(tokenSource!) == "none"
            return !(noToken && !hasAPIKey && email == nil && subscriptionType == nil)
        }
    }

    /// What `method` reports.
    public enum AuthMethod: String, Sendable {
        case subscription
        case apiKey = "api_key"
        case bedrock
        case customEndpoint = "custom_endpoint"
    }

    /// A custom endpoint the account's sessions use.
    public enum Endpoint: Sendable, Equatable {
        /// Crow's own gateway, by host only.
        case gateway(host: String?)
        /// Any other `ANTHROPIC_BASE_URL`.
        case custom
    }

    /// `method` and `label` for an account. The first rule that matches wins:
    ///
    /// 1. `apiProvider` `bedrock`: Amazon Bedrock.
    /// 2. A custom endpoint: Crow's gateway reads `Gateway (<host>)`, any other
    ///    base URL "Custom API endpoint". A proxy's token looks like an API
    ///    key, so this comes before the API key rule.
    /// 3. An API key: "Claude API Key".
    /// 4. A plan: "Claude <plan> Subscription".
    /// 5. Otherwise both nil.
    public static func describe(
        _ info: AccountInfo, endpoint: Endpoint?
    ) -> (method: AuthMethod?, label: String?) {
        if info.apiProvider == "bedrock" { return (.bedrock, "Amazon Bedrock") }
        if let endpoint {
            switch endpoint {
            case .gateway(let host):
                return (.customEndpoint, host.map { "Gateway (\($0))" } ?? "Gateway")
            case .custom:
                return (.customEndpoint, "Custom API endpoint")
            }
        }
        if info.hasAPIKey { return (.apiKey, "Claude API Key") }
        if let plan = info.subscriptionType { return (.subscription, subscriptionLabel(plan)) }
        return (nil, nil)
    }

    /// The host of a gateway base URL, lowercased; nil when it has none.
    public static func host(ofBaseURL baseURL: String) -> String? {
        guard let host = URLComponents(string: baseURL.trimmingCharacters(in: .whitespaces))?.host,
              !host.isEmpty else { return nil }
        return host.lowercased()
    }
}

// MARK: - Accounts

/// One Claude account Crow can sign in: one Claude config dir (crow#1616).
///
/// `default` is the login shell's `CLAUDE_CONFIG_DIR`, or `~/.claude`. Every
/// other distinct `CLAUDE_CONFIG_DIR` in a workspace's `sessionEnv` is one more
/// account, keyed by its real path, so two workspaces naming the same dir
/// share one. Rows are labelled with workspace names, never paths.
public struct ClaudeAccount: Sendable, Equatable {
    public static let defaultID = "default"
    public static let configDirKey = "CLAUDE_CONFIG_DIR"

    /// `default`, or `dir-` and a hash of the real path. Opaque to clients.
    public var id: String
    /// The `CLAUDE_CONFIG_DIR` a process for this account gets. Nil for the
    /// default account, whose processes keep the login shell's value (setting
    /// it to `~/.claude` explicitly is not the same login to Claude Code).
    public var configDir: String?
    /// The workspaces whose sessions use it, by name, sorted. The default
    /// account lists the workspaces that set no dir of their own.
    public var workspaces: [String]
    /// The same workspaces, by id.
    public var workspaceIDs: [UUID]
    /// Every one of `workspaces` has a Crow gateway, so every session on this
    /// account goes through one. Always false for the default account, which
    /// also serves sessions outside any workspace.
    public var throughGateway: Bool
    /// Those gateways' hosts, sorted (no path, no header).
    public var gatewayHosts: [String]

    public var isDefault: Bool { id == Self.defaultID }

    /// "Default", or the workspace names.
    public var name: String {
        isDefault ? "Default" : workspaces.joined(separator: ", ")
    }

    public init(
        id: String, configDir: String?, workspaces: [String], workspaceIDs: [UUID] = [],
        throughGateway: Bool = false, gatewayHosts: [String] = []
    ) {
        self.id = id
        self.configDir = configDir
        self.workspaces = workspaces
        self.workspaceIDs = workspaceIDs
        self.throughGateway = throughGateway
        self.gatewayHosts = gatewayHosts
    }

    /// The custom endpoint every session on this account uses, if any: Crow's
    /// gateway when all its workspaces have one, else an `ANTHROPIC_BASE_URL`
    /// in the account's environment.
    public func endpoint(environment: [String: String]) -> ClaudeAuth.Endpoint? {
        if throughGateway {
            return .gateway(host: gatewayHosts.isEmpty ? nil : gatewayHosts.joined(separator: ", "))
        }
        if let base = environment["ANTHROPIC_BASE_URL"], !base.trimmingCharacters(in: .whitespaces).isEmpty {
            return .custom
        }
        return nil
    }
}

public enum ClaudeAccounts {
    /// The login shell's `CLAUDE_CONFIG_DIR` when set and non-blank, else
    /// `<home>/.claude`.
    public static func defaultConfigDir(loginEnv: [String: String], home: String) -> String {
        if let dir = loginEnv[ClaudeAccount.configDirKey]?.trimmingCharacters(in: .whitespaces), !dir.isEmpty {
            return expand(dir, home: home) ?? dir
        }
        return (home as NSString).appendingPathComponent(".claude")
    }

    /// A configured dir with a leading `~` expanded; nil when it is blank or
    /// not absolute.
    static func expand(_ raw: String, home: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        var path = value
        if path == "~" {
            path = home
        } else if path.hasPrefix("~/") {
            path = (home as NSString).appendingPathComponent(String(path.dropFirst(2)))
        }
        return path.hasPrefix("/") ? path : nil
    }

    /// The dir a workspace sets in `sessionEnv`, expanded; nil when it sets none.
    public static func configuredDir(of workspace: WorkspaceInfo, home: String) -> String? {
        workspace.sessionEnv?[ClaudeAccount.configDirKey].flatMap { expand($0, home: home) }
    }

    /// Symlinks resolved and the path standardised. Works for a dir that
    /// doesn't exist yet.
    public static func realPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// `dir-` and 16 hex digits of a 64-bit FNV-1a hash of the real path:
    /// stable across runs, and no path in the id.
    public static func id(forRealPath path: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return "dir-" + String(repeating: "0", count: 16 - hex.count) + hex
    }

    /// Every account: `default` first, then one per distinct real dir that a
    /// workspace's `sessionEnv` names, sorted by name.
    public static func resolve(
        workspaces: [WorkspaceInfo],
        loginEnv: [String: String],
        home: String,
        realPath: (String) -> String = realPath
    ) -> [ClaudeAccount] {
        let defaultReal = realPath(defaultConfigDir(loginEnv: loginEnv, home: home))
        var defaultMembers: [WorkspaceInfo] = []
        // real path → (configured dir as first written, workspaces)
        var others: [String: (dir: String, members: [WorkspaceInfo])] = [:]
        for workspace in workspaces.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
            guard let dir = configuredDir(of: workspace, home: home) else {
                defaultMembers.append(workspace)
                continue
            }
            let real = realPath(dir)
            if real == defaultReal {
                defaultMembers.append(workspace)
            } else {
                others[real, default: (dir, [])].members.append(workspace)
            }
        }
        var accounts = [ClaudeAccount(
            id: ClaudeAccount.defaultID, configDir: nil,
            workspaces: defaultMembers.map(\.name), workspaceIDs: defaultMembers.map(\.id))]
        let rest = others.map { real, entry -> ClaudeAccount in
            let gateways = entry.members.compactMap { ws -> WorkspaceGateway? in
                guard let gateway = ws.gateway, !gateway.isEmpty else { return nil }
                return gateway
            }
            let all = gateways.count == entry.members.count
            let hosts = all ? Array(Set(gateways.compactMap { ClaudeAuth.host(ofBaseURL: $0.baseURL) })).sorted() : []
            return ClaudeAccount(
                id: id(forRealPath: real), configDir: entry.dir,
                workspaces: entry.members.map(\.name), workspaceIDs: entry.members.map(\.id),
                throughGateway: all, gatewayHosts: hosts)
        }
        accounts += rest.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return accounts
    }

    /// The account a workspace's sessions use; the default account when the
    /// workspace is nil or sets no dir of its own.
    public static func account(
        for workspace: WorkspaceInfo?,
        in accounts: [ClaudeAccount]
    ) -> ClaudeAccount {
        let fallback = accounts.first(where: \.isDefault)
            ?? ClaudeAccount(id: ClaudeAccount.defaultID, configDir: nil, workspaces: [])
        guard let workspace else { return fallback }
        return accounts.first { !$0.isDefault && $0.workspaceIDs.contains(workspace.id) } ?? fallback
    }
}
