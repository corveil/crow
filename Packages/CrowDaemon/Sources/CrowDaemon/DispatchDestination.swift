import CrowCore
import Foundation

/// One place dispatch asks for runs and sends them (crow#1824, ADR 0057): a
/// Corveil base URL and the key for the dispatch calls.
///
/// The key is the workspace's **machine key** when one is set, else its
/// gateway key, as before machine keys existed. It is its own type, apart from
/// ``MachineHeartbeatService/Destination``, so the two can't be mixed up: the
/// heartbeat, the live-session push and log sync send only the gateway key,
/// and only dispatch ever holds a machine key.
///
/// A machine key that can't be used (a hand-edited value, or an `op://` item
/// that holds something else) leaves `key` empty and says why in
/// ``keyProblem``. Nothing is sent then, and dispatch never goes back to the
/// gateway key by itself.
struct DispatchDestination: Sendable, Equatable {
    enum KeyKind: String, Sendable {
        case gateway = "gateway_key"
        case machine = "machine_key"
    }

    /// A hash of the base URL and key, so a status never needs the key to name
    /// it. For a gateway key, the id the heartbeat's destination has too.
    let id: String
    let baseURL: String
    let key: String
    let keyKind: KeyKind
    let workspaces: [String]
    /// Why `key` is empty.
    var keyProblem: String?
    /// The Corveil org these workspaces' gateways belong to, from the Corveil
    /// connection or as the operator confirmed it: a machine key must be that
    /// org's. Nil for a gateway key, which is its own org's. Nil with a machine
    /// key means nobody has said, and then nothing is taken or sent
    /// (``orgProblem(whoami:)``). Part of ``id``, so the org is checked again
    /// once it changes.
    var expectedOrg: String?

    // MARK: - Building

    /// The uploading workspaces' dispatch destinations, grouped by key. The
    /// second value is true when a key is an `op://` reference that didn't
    /// resolve: the only failure a later read can fix.
    static func all(
        in config: AppConfig, resolveSecret: (String) -> String?
    ) -> ([DispatchDestination], unresolved: Bool) {
        // No machine key: exactly the heartbeat's destinations.
        var rest = config
        rest.workspaces = config.workspaces.filter { $0.gateway?.machineKey == nil }
        let (plain, plainUnresolved) = MachineHeartbeatService.destinations(in: rest, resolveSecret: resolveSecret)
        var unresolved = plainUnresolved
        var list = plain.map {
            DispatchDestination(id: $0.id, baseURL: $0.baseURL, key: $0.apiKey, keyKind: .gateway,
                                workspaces: $0.workspaces)
        }

        struct Group { var base: String; var key: String; var problem: String?; var org: String?; var names: [String] }
        var groups: [String: Group] = [:]
        for workspace in config.workspaces where workspace.uploadSessionLogs {
            guard let gateway = workspace.gateway, let stored = gateway.machineKey else { continue }
            let base = CorveilGatewayMigration.normalizedBaseURL(gateway.baseURL)
            guard !base.isEmpty else { continue }
            var key = "", problem: String?
            if CorveilMachineKey.isReference(stored) {
                guard let value = LogSyncCollector.resolveRef(stored, resolveSecret: resolveSecret) else {
                    unresolved = true
                    continue
                }
                key = GatewayKeys.bare(value)
                if !CorveilMachineKey.isKey(key) {
                    problem = "the op:// reference for workspace \(workspace.name)'s machine key holds something "
                        + "that isn't a machine key"
                }
            } else {
                key = stored.trimmingCharacters(in: .whitespacesAndNewlines)
                if !CorveilMachineKey.isKey(key) {
                    problem = "the machine key stored for workspace \(workspace.name) isn't a whole machine key"
                }
            }
            if let why = problem {
                problem = "\(why). Nothing is sent with the gateway key instead. \(Self.fix(workspace.name))"
                key = ""
            }
            // A value that can't be used is one group per workspace: its
            // problem names it.
            let org = expectedOrg(gateway, config)
            let id = SHA256Digest.hex(Array(
                "machine-key\n\(base)\n\(key.isEmpty ? "unusable:\(workspace.id.uuidString)" : key)\n\(org ?? "")".utf8))
            groups[id, default: Group(base: base, key: key, problem: problem, org: org, names: [])]
                .names.append(workspace.name)
        }
        list += groups.map { id, g in
            DispatchDestination(id: id, baseURL: g.base, key: g.key, keyKind: .machine, workspaces: g.names.sorted(),
                                keyProblem: g.problem, expectedOrg: g.org)
        }
        return (list.sorted { ($0.baseURL, $0.id) < ($1.baseURL, $1.id) }, unresolved)
    }

    /// The org `gateway` belongs to: the Corveil connection's word where it
    /// manages the gateway, else the operator's.
    static func expectedOrg(_ gateway: WorkspaceGateway, _ config: AppConfig) -> String? {
        let org = CorveilGatewayMigration.managedOrgKey(for: gateway, config: config)?.orgID ?? gateway.machineKeyOrg
        return org.flatMap { $0.isEmpty ? nil : $0.lowercased() }
    }

    /// Whether `workspace`'s dispatch key is an `op://` reference: its machine
    /// key when it has one, else its gateway key.
    static func hasKeyReference(_ workspace: WorkspaceInfo) -> Bool {
        guard let gateway = workspace.gateway else { return false }
        if let stored = gateway.machineKey { return CorveilMachineKey.isReference(stored) }
        return MachineHeartbeatService.hasKeyReference(gateway)
    }

    /// A digest of everything the destinations depend on: the heartbeat's, and
    /// the stored machine keys with the org each must be of.
    static func signature(_ config: AppConfig) -> String {
        let parts = [MachineHeartbeatService.signature(config)]
            + config.workspaces.filter(\.uploadSessionLogs).compactMap { workspace -> String? in
                guard let gateway = workspace.gateway, let key = gateway.machineKey else { return nil }
                return "machine-key:\(workspace.id.uuidString):\(expectedOrg(gateway, config) ?? "-"):\(key)"
            }
        return SHA256Digest.hex(Array(parts.joined(separator: "\n").utf8))
    }

    /// Every machine key `config` stores, for redacting by value. An `op://`
    /// reference isn't read: what it resolves to is only used when it has a
    /// machine key's shape, which the shape pass covers.
    static func storedMachineKeys(_ config: AppConfig) -> [String] {
        ([config.managerGateway] + config.workspaces.map(\.gateway)).compactMap { $0?.machineKey }
            .filter { !$0.isEmpty && !CorveilMachineKey.isReference($0) }
    }

    // MARK: - Saying what went wrong

    private static func fix(_ workspace: String) -> String {
        "Set it again with `crow gateway machine-key set --workspace \"\(workspace)\"`, or remove it with "
            + "`crow gateway machine-key clear --workspace \"\(workspace)\"`"
    }

    /// An error answer to a call sent with ``key``, for a log or an error. A
    /// machine key Corveil refuses is named as that, with what to do: dispatch
    /// stops there and never tries the gateway key in its place.
    func errorText(_ reply: CorveilReply) -> String {
        guard keyKind == .machine, reply.status == 401 else { return reply.errorText }
        return "Corveil refused the machine key of workspace \(workspaces.joined(separator: ", ")) "
            + "(\(reply.errorText)). It may be revoked or for another Corveil, or this Corveil may be too old for "
            + "machine keys. Nothing is sent with the gateway key instead. \(Self.fix(workspaces.first ?? ""))"
    }

    /// Why this key can't be used here, given the `whoami` answer that says
    /// whose it is, or nil. A run queued in one org must never start in, or be
    /// sent for, a workspace on another org's gateway (ADR 0020), and a machine
    /// key is pasted in by hand. An org nobody has confirmed is a problem too:
    /// Crow never guesses that the two match.
    func orgProblem(whoami body: Data) -> String? {
        guard keyKind == .machine else { return nil }
        let names = workspaces.joined(separator: ", ")
        let org = MachineDispatchService.orgID(body)
        guard let expectedOrg else {
            return "Crow doesn't know which Corveil org the gateway of workspace \(names) belongs to, so it takes and "
                + "sends nothing there. The machine key belongs to \(Self.describe(org, MachineDispatchService.orgName(body))). "
                + "If the gateway's own key is of that org too, run `\(Self.confirmOrg(workspaces, org))`"
        }
        guard org?.lowercased() != expectedOrg else { return nil }
        return "the machine key of workspace \(names) belongs to another Corveil org than the workspace's gateway. "
            + "Nothing is sent with the gateway key instead. \(Self.fix(workspaces.first ?? ""))"
    }

    /// The command that confirms a gateway's org. The id comes from a server
    /// and the line is for pasting into a shell, so only a UUID is put in it.
    static func confirmOrg(_ workspaces: [String], _ org: String?) -> String {
        "crow gateway machine-key confirm-org" + workspaces.map { " --workspace \"\($0)\"" }.joined()
            + " --org " + (org.flatMap(CorveilMachineKey.orgID) ?? "ORG_ID")
    }

    private static func describe(_ org: String?, _ name: String?) -> String {
        guard let org else { return "an org Corveil didn't name" }
        let shown = String((name ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map(Character.init).prefix(80))
        return shown.isEmpty ? "org \(org.prefix(80))" : "org \(shown) (\(org.prefix(80)))"
    }
}
