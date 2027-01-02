import Foundation

/// Credential handling for the cross-platform web Settings UI (CROW-581).
///
/// The desktop app edits `AppConfig` in-process, so its credential fields never
/// leave the machine. The web Settings modal, however, ships the whole config to
/// a browser to render the form. Several fields hold secrets that must **not** be
/// sent as plaintext, and — per the product decision — are **desktop-only,
/// read-only on the web**:
///   - `jiraCredential.tokenRef` (Jira API token — `op://` ref or plaintext)
///   - `managerGateway.customHeaders` values (AI-gateway auth headers)
///   - each `workspaces[].gateway.customHeaders` value (per-workspace gateway auth)
///   - each `workspaces[].gateway.machineKey` (the Corveil machine key, ADR 0057)
///   - `corveilConnection.oauth` token strings (Corveil OAuth access / refresh /
///     registration-access tokens — CROW-1118)
///   - `corveilConnection.orgKeySecrets` values (per-org `sk-citadel-…` gateway
///     keys — CROW-1121)
///
/// So the web round-trip is deliberately trivial: **strip** the credential values
/// on the way out (the browser shows names/URLs/username read-only but never the
/// value), and on the way back **restore** the currently-stored credential fields
/// verbatim — the browser can neither change nor clear them. There is no merge,
/// no sentinel, and no path by which a web write can blank a stored `op://` ref.
public enum SettingsSecrets {
    /// Return a copy of `config` with every credential **value** blanked, safe to
    /// serialize to the browser.
    ///
    /// Only the values are cleared, not the surrounding structure: the Jira
    /// `username`, each gateway `baseURL`, and the gateway header **names** pass
    /// through so the read-only web view can show what's configured. Blanking only
    /// the header values (leaving the keys) keeps `WorkspaceGateway`'s
    /// both-or-neither decode invariant satisfied — a stripped gateway still has a
    /// non-empty `customHeaders` dict and a non-empty `baseURL`, so it round-trips
    /// through `JSONDecoder` unchanged in shape.
    public static func strippedForTransport(_ config: AppConfig) -> AppConfig {
        var c = config
        if c.jiraCredential != nil { c.jiraCredential?.tokenRef = "" }
        // Web-access password (CROW-593): blank the hash + salt but keep the block
        // present, so the read-only web view can show "a password is set" without
        // ever seeing the hash.
        if c.webAuth != nil { c.webAuth?.hashB64 = ""; c.webAuth?.saltB64 = "" }
        // MCP bearer tokens (CROW-1004): blank the hash but keep the record, so the
        // Settings UI can list, identify and revoke tokens without ever holding
        // material that could authenticate as one.
        c.mcpTokens = c.mcpTokens.map { token in
            var t = token
            t.hashB64 = ""
            return t
        }
        // OAuth grants (CROW-1465): blank the refresh-token hash for the same
        // reason. The client name, scopes and dates still reach Settings so a grant
        // can be identified and revoked.
        c.mcpOAuthGrants = c.mcpOAuthGrants.map { grant in
            var g = grant
            g.refreshTokenHashB64 = ""
            return g
        }
        if let gateway = c.managerGateway { c.managerGateway = stripHeaderValues(gateway) }
        c.workspaces = c.workspaces.map { workspace in
            var w = workspace
            if let gateway = w.gateway { w.gateway = stripHeaderValues(gateway) }
            return w
        }
        // Session-log collector (CROW-1070): the `logSync` block now holds only
        // behavior knobs (retention / quiet period / upload cap) — no credential
        // and no opt-in — so there is nothing to strip. Both the opt-in and the
        // upload credential are the per-workspace gateway, handled above.
        //
        // Corveil connection (CROW-1118): blank the OAuth token strings but keep
        // the rest of the block (base URL, client id, connected user, per-org key
        // metadata, token expiry) so the read-only Integrations view can show
        // what's connected without ever seeing a token. Like a gateway header
        // value, only the secret is blanked, not the surrounding structure — the
        // block still decodes unchanged in shape.
        //
        // The per-org gateway-key *values* (`orgKeySecrets`, CROW-1121) are the
        // same kind of secret as the OAuth tokens: blank the values but keep the
        // org-id keys, so the read-only view still knows which orgs are
        // provisioned (the same information `orgKeys` metadata already carries)
        // without holding a spendable `sk-citadel-…` key.
        if c.corveilConnection != nil {
            c.corveilConnection?.oauth.accessToken = ""
            c.corveilConnection?.oauth.refreshToken = ""
            c.corveilConnection?.oauth.registrationAccessToken = ""
            let blankedOrgKeys = c.corveilConnection?.orgKeySecrets.mapValues { _ in "" } ?? [:]
            c.corveilConnection?.orgKeySecrets = blankedOrgKeys
        }
        return c
    }

    /// Return `incoming` (a browser-edited config) with its three credential
    /// fields overwritten by the values currently stored in `current` — the
    /// authoritative source. Because the credentials are read-only on the web,
    /// whatever the browser sent for them is ignored entirely and the stored
    /// values win: an untouched round-trip is a no-op, and a buggy or hostile
    /// client can neither replace nor erase a stored token/header.
    ///
    /// Per-workspace gateways are matched to `current` by workspace `id`. A
    /// workspace present in `incoming` but not in `current` (e.g. one just added
    /// from the web) is forced to **no gateway**: the web can't author one at
    /// creation, and the secure per-workspace gateway route matches an existing id,
    /// so a non-nil gateway on a new id can only be a crafted blob. Enforcing that
    /// here — rather than trusting the incoming value — stops a remote `set-config`
    /// from planting a plaintext key that the managed-defaults path (CROW-2841)
    /// would then opt into log-sync, redirecting transcripts to a destination Crow
    /// never bound.
    public static func preservingSecrets(incoming: AppConfig, current: AppConfig?) -> AppConfig {
        var result = incoming
        result.jiraCredential = current?.jiraCredential
        // The web password is set/cleared only via the `set-web-password` RPC, never
        // through `set-config`, so a config round-trip always restores the stored
        // value (a browser can neither change nor blank it here).
        result.webAuth = current?.webAuth
        // MCP bearer tokens (CROW-1004) follow `webAuth` exactly: they are minted and
        // revoked only through the local-only `mcp-token-*` RPCs, never `set-config`.
        //
        // ⚠️ This line is load-bearing. `strippedForTransport` above sends the token
        // records to the browser with blank hashes so Settings can render them; if a
        // returning config were trusted, an authenticated remote peer could POST a
        // `set-config` carrying a token record whose hash it chose — minting itself a
        // credential for the very MCP surface the token gates. Restoring from
        // `current` means a round-trip is a no-op regardless of what came back.
        result.mcpTokens = current?.mcpTokens ?? []
        // OAuth grants (CROW-1465) are load-bearing in the same way: a trusted
        // incoming grant would let a remote peer plant a refresh-token hash it
        // chose. Grants are created only by the consent page and removed only by
        // `mcp-token-revoke`, so a round-trip restores them verbatim.
        result.mcpOAuthGrants = current?.mcpOAuthGrants ?? []
        result.managerGateway = current?.managerGateway
        // Corveil connection (CROW-1118): authored only through the local-only
        // Connect (OAuth) flow and its CLI verbs (corveil/crow#1120) plus the
        // org-provisioning flow (corveil/crow#1121), never `set-config`. Restore
        // the whole block from `current` — exactly like `managerGateway` above —
        // so a browser can neither read the OAuth tokens or per-org key values
        // (both blanked by `strippedForTransport`) nor change or clear the
        // connection through a config save. A nil `current` drops it, so a client
        // can't introduce a forged connection when no config is stored yet.
        result.corveilConnection = current?.corveilConnection
        // Session-log collector (CROW-1070): the `logSync` block is now ordinary,
        // non-secret behavior tuning, so — unlike the gateways/tokens above — it is
        // NOT restored from `current`; the browser's edited knobs round-trip
        // through `set-config` like Telemetry / Cleanup. It can't carry a credential
        // or redirect an upload (both are the per-workspace gateway), so there is
        // nothing here for a remote peer to abuse.
        if let current {
            let currentGatewaysByID = Dictionary(
                current.workspaces.map { ($0.id, $0.gateway) },
                uniquingKeysWith: { first, _ in first })
            result.workspaces = result.workspaces.map { workspace in
                var w = workspace
                // Known id → restore its stored gateway; unknown id (a just-added
                // workspace) → force nil, never trusting the incoming value (see the
                // doc comment above). `currentGatewaysByID[id]` is a double optional
                // (`WorkspaceGateway??`): `?? nil` collapses both "id absent" and
                // "id present with a nil gateway" to nil, and yields the stored
                // gateway when present.
                w.gateway = currentGatewaysByID[workspace.id] ?? nil
                return w
            }
        } else {
            // No stored config to restore from — drop any gateway the browser
            // sent so a plaintext value can't be introduced via the web path.
            result.workspaces = result.workspaces.map { workspace in
                var w = workspace
                w.gateway = nil
                return w
            }
        }
        return result
    }

    /// Blank a gateway's header values and machine key while keeping its header
    /// names and `baseURL`.
    private static func stripHeaderValues(_ gateway: WorkspaceGateway) -> WorkspaceGateway {
        WorkspaceGateway(
            baseURL: gateway.baseURL,
            customHeaders: gateway.customHeaders.mapValues { _ in "" },
            // Not a secret (CROW-1407) — kept so the browser can show it.
            codexUpstream: gateway.codexUpstream,
            // The machine key (ADR 0057): blanked, so the browser can tell one
            // is set.
            machineKey: gateway.machineKey.map { _ in "" },
            machineKeyOrg: gateway.machineKeyOrg)
    }
}
