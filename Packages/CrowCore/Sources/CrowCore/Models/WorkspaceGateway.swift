import Foundation

/// Per-workspace (or per-Manager) AI gateway configuration. When present, the
/// `claude` launches it applies to inherit `ANTHROPIC_BASE_URL` (from `baseURL`)
/// and `ANTHROPIC_CUSTOM_HEADERS` (from `customHeaders`, serialized to
/// newline-separated `Name: Value` lines). When absent, those env vars are
/// explicitly unset before launch so a global `~/.zshrc` export — or a sibling
/// workspace's gateway — doesn't bleed in (CROW-402).
///
/// A header value may be a plaintext string or a secret reference. `op://…`
/// references are resolved at launch via the 1Password CLI (`op read`) so the
/// secret never lands at rest in `config.json`; any other value is treated
/// literally (plaintext — stored in `config.json`, so warn in the UI).
public struct WorkspaceGateway: Codable, Sendable, Equatable {
    public var baseURL: String
    public var customHeaders: [String: String]
    /// Whether — and how — **Codex** launches route through this gateway too
    /// (CROW-1407, ADR 0030). `nil` (the default, and every gateway written
    /// before this field existed) means Codex is *not* routed: it launches
    /// exactly as it did before, talking to OpenAI directly. Set, Codex is
    /// pointed at the gateway's Corveil `/v1/responses` passthrough with
    /// `X-Corveil-Upstream` chosen by this value. Opt-in because the
    /// `chatgpt_codex` upstream forwards the user's ChatGPT subscription token,
    /// which OpenAI does not document (see ADR 0030).
    ///
    /// Not a secret — it travels to the browser unredacted — but it is written
    /// only through the local-only gateway doors, like the rest of the struct.
    public var codexUpstream: CodexUpstream?
    /// The workspace's Corveil **machine key**, or an `op://` reference to one
    /// (ADR 0057): what crowd sends on the dispatch calls in place of the key
    /// in ``customHeaders``. `nil` means none is set, and dispatch uses that
    /// key as before.
    ///
    /// A secret, and one no agent may hold: it can start sessions on its
    /// owner's machines. Only crowd's dispatch code reads it
    /// (`DispatchDestination`). It isn't a header on purpose, because every
    /// header here is exported to the agents. No read returns it, not even
    /// `gateway-get` with `reveal`. An empty string means "set, value
    /// withheld" (what a browser gets), or a hand-edited value that can't be
    /// used. It never means "none": dispatch then fails, and says so, rather
    /// than going back to the gateway key.
    public var machineKey: String?
    /// The id of the Corveil org this gateway's own key belongs to, as the
    /// operator confirmed it (`crow gateway machine-key confirm-org`, ADR
    /// 0057). A machine key is only used when it is that org's. Corveil won't
    /// say whose a plain gateway key is, so for a gateway the Corveil
    /// connection doesn't manage nothing else can tell; while it is `nil`
    /// there, dispatch takes and sends nothing with the machine key. It goes
    /// when the gateway's key or address changes. Not a secret.
    public var machineKeyOrg: String?

    public init(
        baseURL: String, customHeaders: [String: String], codexUpstream: CodexUpstream? = nil,
        machineKey: String? = nil, machineKeyOrg: String? = nil
    ) {
        self.baseURL = baseURL
        self.customHeaders = customHeaders
        self.codexUpstream = codexUpstream
        self.machineKey = machineKey
        self.machineKeyOrg = machineKeyOrg
    }

    /// Whether this gateway has anything to apply. A gateway whose `baseURL` is
    /// blank and whose `customHeaders` is empty is treated as "no gateway".
    public var isEmpty: Bool {
        baseURL.trimmingCharacters(in: .whitespaces).isEmpty && customHeaders.isEmpty
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedBaseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        let decodedHeaders = try container.decodeIfPresent([String: String].self, forKey: .customHeaders) ?? [:]

        // Reject a half-filled block at parse time (CROW-402): a baseURL with no
        // headers can't authenticate against the gateway, and headers with no
        // baseURL have nothing to attach to. Both-empty is allowed (it just means
        // "no gateway"); both-present is the valid case.
        let hasBaseURL = !decodedBaseURL.trimmingCharacters(in: .whitespaces).isEmpty
        let hasHeaders = !decodedHeaders.isEmpty
        if hasBaseURL != hasHeaders {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "gateway must set both baseURL and customHeaders, or neither (got baseURL: \(hasBaseURL ? "present" : "empty"), customHeaders: \(hasHeaders ? "present" : "empty"))"
                )
            )
        }

        baseURL = decodedBaseURL
        customHeaders = decodedHeaders
        // Lenient on purpose: an unrecognized value (a newer Crow wrote a mode
        // this build doesn't know) must not fail the decode — a gateway that
        // won't decode makes `ConfigStore.loadConfig` return nil, and the next
        // write then replaces the whole config with defaults. Unknown reads as
        // "Codex not routed", the conservative answer.
        codexUpstream = (try? container.decodeIfPresent(String.self, forKey: .codexUpstream))
            .flatMap { $0 }
            .flatMap(CodexUpstream.init(rawValue:))
        // Lenient for the same reason. A value that isn't a string reads as
        // set but unusable, never as "no machine key".
        if container.contains(.machineKey), (try? container.decodeNil(forKey: .machineKey)) != true {
            machineKey = (try? container.decode(String.self, forKey: .machineKey)) ?? ""
        } else {
            machineKey = nil
        }
        // Anything but a string reads as not confirmed, which stops dispatch.
        machineKeyOrg = (try? container.decodeIfPresent(String.self, forKey: .machineKeyOrg)).flatMap { $0 }
    }

    private enum CodingKeys: String, CodingKey {
        case baseURL, customHeaders, codexUpstream, machineKey, machineKeyOrg
    }
}

/// How a Codex launch routed through a ``WorkspaceGateway`` picks its Corveil
/// upstream (CROW-1407). Corveil's `/v1/responses` passthrough forwards Codex's
/// own `Authorization` unchanged and reads `X-Corveil-Upstream` to know where:
/// a ChatGPT sign-in token only works against the ChatGPT Codex backend, an
/// OpenAI API key only against the OpenAI API — so the value has to match how
/// Codex is signed in, or every request fails.
public enum CodexUpstream: String, Codable, Sendable, Equatable, CaseIterable {
    /// Read Codex's own sign-in (`$CODEX_HOME/auth.json` `auth_mode`) at launch:
    /// ChatGPT → `chatgpt_codex`, API key → `openai_api`.
    case auto
    /// Always `X-Corveil-Upstream: chatgpt_codex` (ChatGPT subscription sign-in).
    case chatgptCodex = "chatgpt_codex"
    /// Always `X-Corveil-Upstream: openai_api` (OpenAI API key).
    case openaiAPI = "openai_api"
}

extension WorkspaceGateway {
    /// Parse a multiline `Name: Value` editor string into a header map. Blank
    /// lines are ignored; each line's first `:` splits name from value. Used by
    /// the Settings UI so a free-text editor maps to the `customHeaders` dict.
    public static func parseHeaderLines(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            result[name] = value
        }
        return result
    }

    /// Render a header map as a multiline `Name: Value` editor string (sorted by
    /// name for stable display).
    public static func headerLines(from headers: [String: String]) -> String {
        headers
            .sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "\n")
    }

    /// Whether a header *value* was stored with literal surrounding quote
    /// characters — a shell-quoting slip (`--header 'X-Api-Key: "Bearer sk-…"'`)
    /// that nothing downstream notices (CROW-969). ``GatewayResolver/serializeHeaders(_:)``
    /// interpolates the value verbatim and `ClaudeLaunchArgs.gatewayEnvPrefix`
    /// shell-quotes the whole header line, so the stray quotes reach the gateway
    /// inside `ANTHROPIC_CUSTOM_HEADERS` and it rejects the request — surfacing to
    /// the user as a bare "API error" that names nothing actionable.
    ///
    /// Trimmed first, because the web path stores whatever the browser sent
    /// (`SecretRoutes.buildGateway` filters on trimmed *keys* only, never values).
    ///
    /// A blank or whitespace-only value is **not** wrapped. Blank is the "keep the
    /// secret already stored" signal that `SecretRoutes.mergingPreservedHeaders`
    /// resolves, so treating it as malformed would break every base-URL-only edit.
    ///
    /// Two characters are required so a lone `"` is not read as matching itself,
    /// and both ends must carry the *same* delimiter so `"abc'` — no recognizable
    /// shell slip — passes rather than inventing a rule we can't defend.
    ///
    /// Deliberately **not** enforced in ``init(from:)``: a config already on disk
    /// carrying this mistake must still decode. A decode failure makes
    /// `ConfigStore.loadConfig` return nil, and the next write then replaces every
    /// workspace, job and credential with defaults (the review-Red on #623, noted
    /// at `SecretRoutes.mergingPreservedHeaders`). Writes are guarded instead, and
    /// values already stored are warned about at launch by `GatewayResolver`.
    public static func isQuoteWrapped(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, let first = trimmed.first, let last = trimmed.last
        else { return false }
        return (first == "\"" || first == "'") && first == last
    }

    /// Whether a header *name* carries a quote character a shell left behind.
    ///
    /// Catches the slip ``isQuoteWrapped(_:)`` structurally cannot see: quoting the
    /// whole pair (`--header '"X-Api-Key: sk-…"'`) puts one quote on the name and
    /// the other on the value, so neither half is individually wrapped.
    ///
    /// `"` is rejected anywhere in the name — RFC 9110's `field-name` is a `token`
    /// and `tchar` excludes `"` entirely, so a name containing one can never be a
    /// valid HTTP header whatever the author intended. `'` **is** a legal `tchar`,
    /// so it is rejected only in leading position, where no real header name has
    /// ever put one.
    ///
    /// Deliberately not caught: a *trailing* `'` (legal, and not a recognizable
    /// quoting artifact), and full RFC 9110 token validation — spaces, control
    /// characters and the like. Validation guards new writes only and a stored
    /// config is never re-validated, so broadening the grammar would reject
    /// someone re-saving an untouched, working header for a reason unrelated to
    /// the quoting slip this rule exists for.
    public static func headerNameHasStrayQuote(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.contains("\"") { return true }
        return trimmed.first == "'"
    }
}

extension WorkspaceGateway {
    /// A copy of this gateway with any header carrying `oldSecret` rewritten to
    /// `newSecret`, or `self` unchanged when it carries no such value
    /// (corveil/crow#1124).
    ///
    /// A gateway derived from a Corveil org embeds the org's `sk-citadel-…` key
    /// *inline* as its ``CorveilConnection/gatewayAPIKeyHeader`` value — there is no
    /// live link back to the org — so when that key is rotated the stored gateway
    /// keeps authenticating with the revoked value until it is rewritten here. The
    /// same header is what `LogSyncCollector` reads for the upload credential, so one
    /// rewrite propagates the rotation to both the AI-gateway header and the
    /// log-upload credential.
    ///
    /// Matching is by header **value**, not name: the secret is high-entropy and
    /// unique to the key, so this also catches a manual gateway that stored the same
    /// key under a differently-named header (mirroring
    /// ``LogSyncCollector``'s multi-name credential lookup). A blank `oldSecret`, or
    /// one equal to `newSecret`, is a no-op — nothing to propagate, and matching an
    /// empty value would rewrite unrelated blank headers.
    public func rewritingGatewayKey(from oldSecret: String, to newSecret: String) -> WorkspaceGateway {
        guard !oldSecret.isEmpty, oldSecret != newSecret,
              customHeaders.values.contains(oldSecret)
        else { return self }
        var headers = customHeaders
        for (name, value) in headers where value == oldSecret { headers[name] = newSecret }
        return WorkspaceGateway(
            baseURL: baseURL, customHeaders: headers, codexUpstream: codexUpstream, machineKey: machineKey,
            machineKeyOrg: machineKeyOrg)
    }

    /// This gateway with `stored`'s ``codexUpstream`` carried over when this one
    /// has none (CROW-1407). Every writer that *rebuilds* a gateway from a
    /// request body — the web editor, `crow gateway set`, the Corveil org picker —
    /// constructs a fresh struct from base URL + headers, which would silently
    /// drop the Codex opt-in on any unrelated edit. They run their result through
    /// here so only an explicit change moves it. A clear (`nil` gateway) never
    /// reaches this, so clearing still drops everything.
    public func carryingCodexUpstream(from stored: WorkspaceGateway?) -> WorkspaceGateway {
        guard codexUpstream == nil, let kept = stored?.codexUpstream else { return self }
        var copy = self
        copy.codexUpstream = kept
        return copy
    }

    /// This gateway with `stored`'s ``machineKey`` carried over (ADR 0057), for
    /// the same writers as ``carryingCodexUpstream(from:)``. Only while the base
    /// URL stays the same: a machine key belongs to one Corveil, so it is never
    /// sent to another address because a gateway was edited. The writers say so
    /// when it was left behind. The org the operator confirmed for the gateway
    /// (``machineKeyOrg``) stays only while its headers do too: another key may
    /// be another org's.
    public func carryingMachineKey(from stored: WorkspaceGateway?) -> WorkspaceGateway {
        guard machineKey == nil, let stored, let kept = stored.machineKey,
              CorveilGatewayMigration.normalizedBaseURL(stored.baseURL)
                == CorveilGatewayMigration.normalizedBaseURL(baseURL) else { return self }
        var copy = self
        copy.machineKey = kept
        copy.machineKeyOrg = customHeaders == stored.customHeaders ? stored.machineKeyOrg : nil
        return copy
    }
}
