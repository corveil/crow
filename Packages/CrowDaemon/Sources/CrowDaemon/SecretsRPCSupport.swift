import CrowCore
import CrowEngine
import CrowIPC
import Foundation

/// Param decoding and response encoding for the `gateway-*` / `web-password-*`
/// RPC methods (CROW-815) — the CLI-facing analog of the `SecretRoutes` HTTP
/// bodies. The validation itself is *not* duplicated here: the handlers feed
/// what this decodes straight into ``SecretRoutes/buildGateway(_:)`` and
/// ``SecretRoutes/mergingPreservedHeaders(incoming:stored:)``, which own the
/// both-or-neither invariant and the "blank value keeps the stored secret"
/// contract.
///
/// These methods are reachable over the local Unix socket only — the `/rpc`
/// WebSocket path refuses them in ``RPCWebSocketHandler/localOnlyDenial(for:devRoot:)``.
enum SecretsRPC {
    /// Which gateway a `gateway-*` call addresses.
    enum GatewayTarget: Equatable {
        case manager
        /// A workspace, referenced by UUID or by name (see ``resolveWorkspace(_:in:)``).
        case workspace(String)
    }

    /// Decode the target selector: exactly one of `target: "manager"` or
    /// `workspace: "<name|uuid>"`.
    static func decodeTarget(_ params: [String: JSONValue]) throws -> GatewayTarget {
        let target = params["target"]?.stringValue?.trimmingCharacters(in: .whitespaces)
        let workspace = params["workspace"]?.stringValue?.trimmingCharacters(in: .whitespaces)

        switch (target, workspace) {
        case let (.some(target), nil) where !target.isEmpty:
            guard target == "manager" else {
                throw DaemonRPCError.invalidParams("target must be \"manager\" (got \"\(target)\")")
            }
            return .manager
        case let (nil, .some(workspace)) where !workspace.isEmpty:
            return .workspace(workspace)
        case (.some, .some):
            throw DaemonRPCError.invalidParams("target and workspace are mutually exclusive")
        default:
            throw DaemonRPCError.invalidParams("one of target=\"manager\" or workspace=<name|uuid> is required")
        }
    }

    /// Find a workspace by UUID, falling back to a case-insensitive name match.
    ///
    /// Delegates to ``WorkspaceRPC/resolveIndex(_:in:)`` so `gateway-*` and
    /// `workspace-*` can't drift on what `--workspace Corveil` means; the only
    /// thing added here is the error-type translation for the gateway handlers,
    /// which predate `mapRPCError` and throw `DaemonRPCError` directly.
    static func resolveWorkspace(_ ref: String, in config: AppConfig) throws -> Int {
        do {
            return try WorkspaceRPC.resolveIndex(ref, in: config)
        } catch let error as RPCError {
            switch error {
            case .invalidParams(let message): throw DaemonRPCError.invalidParams(message)
            case .applicationError(let message): throw DaemonRPCError.applicationError(message)
            }
        }
    }

    /// Decode `header_lines: ["Name: Value", …]` into a header map.
    ///
    /// Parsing goes through ``WorkspaceGateway/parseHeaderLines(_:)`` so the CLI,
    /// the Settings UI, and the gateway model all split headers the same way. A
    /// blank *value* is preserved (it means "keep the stored secret"); a line
    /// with no colon or a blank name is rejected here rather than silently
    /// dropped, since a typo'd flag should not quietly produce an empty gateway.
    ///
    /// One entry must mean one header. `parseHeaderLines` splits on newlines, so
    /// an entry containing `\n` would smuggle in extra headers past the per-entry
    /// check below — reject embedded newlines instead of silently expanding them.
    static func decodeHeaderLines(_ value: JSONValue?) throws -> [String: String] {
        guard let lines = value?.arrayValue else { return [:] }
        let texts = try lines.map { line -> String in
            guard let text = line.stringValue else {
                throw DaemonRPCError.invalidParams("header_lines must be an array of strings")
            }
            return text
        }
        for text in texts {
            // Quote-wrapped values and quote-carrying names are NOT checked here —
            // `SecretRoutes.buildGateway` owns those rules for both this path and
            // the web's, and every entry decoded here flows into it (see the
            // "gateway-set" handler in RPCHandlers). Adding them here would shadow
            // that message, so the CLI and the browser would report different text
            // for the same mistake (CROW-969). The checks below stay because they
            // are *line-shape* rules: they must run before `parseHeaderLines`
            // collapses these lines into a map.
            //
            // CharacterSet, not `contains("\n")`: Swift treats CRLF as a single
            // Character, so a grapheme comparison misses "\r\n" entirely.
            guard text.rangeOfCharacter(from: .newlines) == nil else {
                throw DaemonRPCError.invalidParams(
                    "A header must be a single line — '\(text)' contains a newline.")
            }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":"),
                  !String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces).isEmpty else {
                throw DaemonRPCError.invalidParams(
                    "'\(text)' is not a valid header. Expected 'Name: Value'.")
            }
        }
        return WorkspaceGateway.parseHeaderLines(texts.joined(separator: "\n"))
    }

    /// Encode a gateway for a `gateway-get` response.
    ///
    /// Header *values* are blanked unless `reveal` — mirroring
    /// `SettingsSecrets.strippedForTransport`, so the default output is safe to
    /// paste into a ticket. Keys and the base URL always pass through.
    static func gatewayJSON(_ gateway: WorkspaceGateway?, reveal: Bool) -> [String: JSONValue] {
        guard let gateway else {
            return ["gateway_set": .bool(false), "base_url": .string(""), "headers": .object([:]),
                    "machine_key": .string("none"), "machine_key_org": .string("")]
        }
        let headers = gateway.customHeaders.mapValues { JSONValue.string(reveal ? $0 : "") }
        return [
            "gateway_set": .bool(true),
            "base_url": .string(gateway.baseURL),
            "headers": .object(headers),
            // CROW-1407: not a secret, so never redacted. `off` = Codex not routed.
            "codex_upstream": .string(gateway.codexUpstream?.rawValue ?? "off"),
            // ADR 0057: which kind is stored. The key itself is never returned,
            // `reveal` or not: nothing needs to read it back.
            "machine_key": .string(machineKeyState(gateway.machineKey)),
            // The org the operator confirmed for a gateway Connect doesn't manage.
            "machine_key_org": .string(gateway.machineKeyOrg ?? ""),
        ]
    }

    /// What `gateway-get` says of a stored machine key: `none`, `set`,
    /// `op_reference`, or `unusable` (a hand-edited value without a machine
    /// key's shape).
    static func machineKeyState(_ stored: String?) -> String {
        guard let stored else { return "none" }
        if CorveilMachineKey.isReference(stored) { return "op_reference" }
        return CorveilMachineKey.isKey(stored.trimmingCharacters(in: .whitespacesAndNewlines)) ? "set" : "unusable"
    }

    /// Whether writing `merged` over `stored` loses its machine key: the
    /// gateway was cleared, or now points at another Corveil.
    static func machineKeyRemoved(from stored: WorkspaceGateway?, by merged: WorkspaceGateway?) -> Bool {
        stored?.machineKey != nil && merged?.machineKey == nil
    }

    /// What a gateway write says about the machine key it left behind or kept.
    static func machineKeyNotes(from stored: WorkspaceGateway?, to merged: WorkspaceGateway?) -> [String: JSONValue] {
        var out: [String: JSONValue] = ["machine_key": .string(machineKeyState(merged?.machineKey))]
        if machineKeyRemoved(from: stored, by: merged) {
            out["machine_key_removed"] = .bool(true)
            out["warnings"] = .array([.string(merged == nil
                ? "The workspace's machine key was removed with the gateway."
                : "The workspace's machine key was removed, because it belongs to the Corveil at the old base URL. "
                    + "Dispatch uses the gateway key until you set one with `crow gateway machine-key set`.")])
        } else if let merged, merged.machineKey != nil, merged.customHeaders != stored?.customHeaders {
            out["warnings"] = .array([.string(
                "The workspace's machine key was kept. If the new gateway key is for another Corveil org, "
                    + "replace the machine key too, with `crow gateway machine-key set`."
                    + (stored?.machineKeyOrg == nil ? "" : " The org you confirmed was the old gateway key's, so "
                        + "dispatch stops here until you run `crow gateway machine-key confirm-org` again."))])
        }
        return out
    }

    // MARK: - gateway-machine-key-set (ADR 0057)

    /// What `gateway-machine-key-set` does to each workspace.
    enum MachineKeyChange: Equatable { case set(String), clear, confirmOrg(String) }

    /// Decode `gateway-machine-key-set`: one or more workspaces, and one of a
    /// key, `clear: true` or an `org` to confirm. An error never quotes the key.
    static func decodeMachineKey(
        _ params: [String: JSONValue]
    ) throws -> (workspaces: [String], change: MachineKeyChange) {
        let refs = try (params["workspaces"]?.arrayValue ?? []).map { value -> String in
            guard let ref = value.stringValue?.trimmingCharacters(in: .whitespaces), !ref.isEmpty else {
                throw DaemonRPCError.invalidParams("workspaces must be workspace names or ids")
            }
            return ref
        }
        guard !refs.isEmpty else {
            throw DaemonRPCError.invalidParams("workspaces must name at least one workspace")
        }
        let given = params["key"].flatMap { $0 == .null ? nil : $0 }
        let org = params["org"].flatMap { $0 == .null ? nil : $0 }
        let clear = params["clear"]?.boolValue == true
        guard [given != nil, org != nil, clear].filter({ $0 }).count <= 1 else {
            throw DaemonRPCError.invalidParams("key, org and clear are mutually exclusive")
        }
        if clear { return (refs, .clear) }
        if let org {
            guard let id = CorveilMachineKey.orgID(org.stringValue ?? "") else {
                throw DaemonRPCError.invalidParams("org must be a Corveil org's id (a UUID), not its name")
            }
            return (refs, .confirmOrg(id))
        }
        guard let key = given?.stringValue else {
            throw DaemonRPCError.invalidParams("key must be a machine key or an op:// reference (or pass clear: true)")
        }
        if let problem = CorveilMachineKey.storageProblem(key) { throw DaemonRPCError.invalidParams(problem) }
        return (refs, .set(key.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// Make one change on every named workspace, or on none.
    static func applyMachineKey(
        _ change: MachineKeyChange, to refs: [String], in config: inout AppConfig
    ) throws -> [String: JSONValue] {
        var indices: [Int] = []
        for ref in refs {
            let index = try resolveWorkspace(ref, in: config)
            guard !indices.contains(index) else { continue }
            let workspace = config.workspaces[index]
            switch change {
            case .clear: break
            case .set:
                // The key goes only to the Corveil this workspace's gateway names.
                guard let gateway = workspace.gateway, RecordingStatus.hasCorveilKey(gateway) else {
                    throw DaemonRPCError.applicationError(
                        "Workspace \(workspace.name) has no Corveil gateway. A machine key goes to its "
                            + "gateway's Corveil, so set the gateway first. Nothing was changed.")
                }
            case .confirmOrg(let org):
                guard let gateway = workspace.gateway, gateway.machineKey != nil else {
                    throw DaemonRPCError.applicationError(
                        "Workspace \(workspace.name) has no machine key, so there is no org to confirm. "
                            + "Nothing was changed.")
                }
                if let managed = CorveilGatewayMigration.managedOrgKey(for: gateway, config: config)?.orgID,
                   managed.lowercased() != org {
                    throw DaemonRPCError.applicationError(
                        "Connect made workspace \(workspace.name)'s gateway for another org (\(managed)). "
                            + "Nothing was changed.")
                }
            }
            indices.append(index)
        }
        for index in indices {
            switch change {
            // The org is the gateway's, not the key's, so a new key keeps it
            // and is checked against it.
            case .set(let key): config.workspaces[index].gateway?.machineKey = key
            case .confirmOrg(let org): config.workspaces[index].gateway?.machineKeyOrg = org
            case .clear:
                config.workspaces[index].gateway?.machineKey = nil
                config.workspaces[index].gateway?.machineKeyOrg = nil
            }
        }

        var warnings: [String] = []
        if case .set = change {
            let unknown = indices.map { config.workspaces[$0] }
                .filter { w in w.gateway.map { DispatchDestination.expectedOrg($0, config) == nil } ?? false }.map(\.name)
            if !unknown.isEmpty {
                warnings.append("Crow doesn't know which Corveil org the gateway of \(unknown.joined(separator: ", ")) "
                    + "belongs to, so dispatch takes and sends nothing there until you confirm it. `crow machine doctor "
                    + "--workspace NAME` says which org the machine key is of and what to run.")
            }
            let off = indices.map { config.workspaces[$0] }.filter { !$0.uploadSessionLogs }.map(\.name)
            if !off.isEmpty {
                warnings.append("Session-log upload is off for \(off.joined(separator: ", ")), so this Mac sends and "
                    + "takes no work there and the machine key isn't used yet.")
            }
            let bases = Set(indices.compactMap { config.workspaces[$0].gateway?.baseURL }
                .map(CorveilGatewayMigration.normalizedBaseURL))
            let others = config.workspaces.filter { w in
                guard w.uploadSessionLogs, let gateway = w.gateway, gateway.machineKey == nil else { return false }
                return bases.contains(CorveilGatewayMigration.normalizedBaseURL(gateway.baseURL))
            }.map(\.name)
            if !others.isEmpty {
                warnings.append("Dispatch still uses the gateway key for \(others.joined(separator: ", ")), on the same "
                    + "Corveil. Set a machine key there too before you narrow the gateway key.")
            }
        }
        return [
            "saved": .bool(true),
            "machine_key": .string(machineKeyState(indices.first.flatMap { config.workspaces[$0].gateway?.machineKey })),
            "machine_key_org": .string(indices.first.flatMap { config.workspaces[$0].gateway?.machineKeyOrg } ?? ""),
            "workspaces": .array(indices.map { .string(config.workspaces[$0].name) }),
            "warnings": .array(warnings.map(JSONValue.string)),
        ]
    }

    /// Decode `gateway-set`'s optional `codex_upstream` (CROW-1407). Absent →
    /// `.keep` (the stored opt-in survives a base-URL/header edit); `"off"` →
    /// `.set(nil)`; a ``CodexUpstream`` raw value → `.set(value)`.
    enum CodexUpstreamChange: Equatable { case keep, set(CodexUpstream?) }

    static func decodeCodexUpstream(_ value: JSONValue?) throws -> CodexUpstreamChange {
        guard let value, value != .null else { return .keep }
        guard let raw = value.stringValue else {
            throw DaemonRPCError.invalidParams("codex_upstream must be a string")
        }
        if raw == "off" { return .set(nil) }
        guard let mode = CodexUpstream(rawValue: raw) else {
            throw DaemonRPCError.invalidParams(
                "codex_upstream must be one of: auto, chatgpt_codex, openai_api, off (got '\(raw)')")
        }
        return .set(mode)
    }
}
