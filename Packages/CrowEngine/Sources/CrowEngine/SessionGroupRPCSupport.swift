import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// Binds ``SessionGroupRules`` to the store and the live sessions (crow#1826).
///
/// MainActor, like every reader and writer of the groups: `list-sessions`,
/// `group-list` and the `group-*` writes each read, change and save in one
/// MainActor block, so two of them can't interleave.
@MainActor
public struct SessionGroupService {
    public let appState: AppState
    private let repo: SessionGroupRepository

    public init(appState: AppState, store: JSONStore) {
        self.appState = appState
        self.repo = SessionGroupRepository(store: store)
    }

    /// Whether crowd places sessions in groups and the sidebar draws them: the
    /// `threads.groups` trial flag.
    public nonisolated static func isOn(_ config: AppConfig?) -> Bool {
        ExperimentFlags.isOn(.threadsGroups, in: config ?? AppConfig())
    }

    /// Every session as the rules see it, with its board issue's epic.
    public func candidates() -> [SessionGroupCandidate] {
        let issues = appState.assignedIssueLookup()
        return appState.sessions.map { SessionGroupCandidate(session: $0, issue: issues.issue(for: $0)) }
    }

    /// Prune, place what qualifies while the flag is on, and save only when
    /// something changed. Returns the state as it now is.
    @discardableResult
    public func reconcile(config: AppConfig?, now: Date = Date()) -> SessionGroupState {
        let next = SessionGroupRules.reconcile(
            repo.state(), sessions: candidates(), joins: Self.isOn(config), now: now)
        repo.save(next)
        return next
    }

    /// Reconcile, apply `body` (one of the by-hand changes), and save. Nothing
    /// is saved when `body` throws, beyond the reconcile.
    public func change<T>(
        config: AppConfig?,
        now: Date = Date(),
        _ body: (inout SessionGroupState, [SessionGroupCandidate]) throws -> T
    ) throws -> (result: T, state: SessionGroupState) {
        var state = reconcile(config: config, now: now)
        let result = try body(&state, candidates())
        repo.save(state)
        return (result, state)
    }
}

/// Parameters and JSON for the `group-*` RPCs and `list-sessions` (crow#1826).
public enum SessionGroupRPC {

    // MARK: Parameters

    public static func groupID(_ params: [String: JSONValue]) throws -> UUID {
        guard let raw = params["group_id"]?.stringValue, let id = UUID(uuidString: raw) else {
            throw RPCError.invalidParams("group_id is required: a group UUID (crow group list)")
        }
        return id
    }

    public static func name(_ params: [String: JSONValue]) throws -> String {
        guard let raw = params["name"]?.stringValue, let name = SessionGroup.validName(raw) else {
            throw RPCError.invalidParams(SessionGroupError.badName.errorDescription ?? "bad name")
        }
        return name
    }

    /// `session_ids` (an array of session UUIDs), or one `session_id`.
    public static func sessionIDs(_ params: [String: JSONValue]) throws -> [UUID] {
        var raws: [String] = []
        if let array = params["session_ids"]?.arrayValue {
            for value in array {
                guard let raw = value.stringValue else {
                    throw RPCError.invalidParams("session_ids must be session UUID strings")
                }
                raws.append(raw)
            }
        } else if let one = params["session_id"]?.stringValue {
            raws = [one]
        }
        guard !raws.isEmpty else {
            throw RPCError.invalidParams("session_ids is required: one or more session UUIDs")
        }
        return try raws.map { raw in
            guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespaces)) else {
                throw RPCError.invalidParams("Not a session UUID: \(raw)")
            }
            return id
        }
    }

    /// Run a rule, turning its refusal into an `invalidParams` the caller sees.
    public static func mapped<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as SessionGroupError {
            throw RPCError.invalidParams(error.errorDescription ?? "\(error)")
        }
    }

    // MARK: JSON

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Members in the order of `sessionOrder` (the sessions' own order), so
    /// the output is stable across calls.
    static func orderedMembers(of groupID: UUID, in state: SessionGroupState, sessionOrder: [UUID]) -> [UUID] {
        let members = Set(state.memberIDs(of: groupID))
        return sessionOrder.filter { members.contains($0) }
    }

    public static func groupJSON(_ group: SessionGroup, memberIDs: [UUID]) -> JSONValue {
        .object([
            "id": .string(group.id.uuidString),
            "name": .string(group.name),
            "origin": .string(group.origin.rawValue),
            "parent_session_id": group.parentSessionID.map { .string($0.uuidString) } ?? .null,
            "epic_key": group.epicKey.map { .string($0) } ?? .null,
            "created_at": .string(timestamp(group.createdAt)),
            "member_ids": .array(memberIDs.map { .string($0.uuidString) }),
        ])
    }

    public static func groupJSON(_ group: SessionGroup, in state: SessionGroupState, sessionOrder: [UUID]) -> JSONValue {
        groupJSON(group, memberIDs: orderedMembers(of: group.id, in: state, sessionOrder: sessionOrder))
    }

    /// `group-list`: every group with its members, and whether the trial flag
    /// that makes the sidebar draw them is on.
    public static func listJSON(_ state: SessionGroupState, sessionOrder: [UUID], enabled: Bool) -> [String: JSONValue] {
        [
            "groups": .array(state.groups.map { groupJSON($0, in: state, sessionOrder: sessionOrder) }),
            "enabled": .bool(enabled),
        ]
    }

    /// `groups` on `list-sessions`: what the sidebar draws a heading from. The
    /// rows carry `group_id`.
    public static func sidebarJSON(_ state: SessionGroupState) -> JSONValue {
        .array(state.groups.map { group in
            .object([
                "id": .string(group.id.uuidString),
                "name": .string(group.name),
                "origin": .string(group.origin.rawValue),
            ])
        })
    }

    /// `group_id` on a `list-sessions` row.
    public static func rowField(_ sessionID: UUID, in state: SessionGroupState) -> JSONValue {
        state.groupID(for: sessionID).map { .string($0.uuidString) } ?? .null
    }
}
