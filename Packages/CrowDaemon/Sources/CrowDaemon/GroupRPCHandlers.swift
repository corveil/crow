import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// Sidebar session groups (crow#1826): `crow group list|create|rename|delete|
/// add|remove`, and the web sidebar's row and heading menus. The rules are
/// `SessionGroupRules` (CrowEngine); each handler reconciles first, so what it
/// returns agrees with the `group_id` on `list-sessions` rows.
///
/// The verbs work whether or not the `threads.groups` trial flag is on. The
/// flag decides whether crowd places sessions by parent and epic, and whether
/// the sidebar draws the groups.
func makeGroupHandlers(appState: AppState, store: JSONStore, devRoot: String) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "group-list": { _ in
            let config = ConfigStore.loadConfig(devRoot: devRoot)
            return await MainActor.run {
                let state = SessionGroupService(appState: appState, store: store).reconcile(config: config)
                return SessionGroupRPC.listJSON(
                    state, sessionOrder: appState.sessions.map(\.id), enabled: SessionGroupService.isOn(config))
            }
        },
        "group-create": { params in
            try await mapRPCError {
                let name = try SessionGroupRPC.name(params)
                let config = ConfigStore.loadConfig(devRoot: devRoot)
                return try await MainActor.run {
                    let service = SessionGroupService(appState: appState, store: store)
                    let (group, _) = try service.change(config: config) { state, _ in
                        try SessionGroupRPC.mapped { try SessionGroupRules.create(name: name, in: &state) }
                    }
                    return ["group": SessionGroupRPC.groupJSON(group, memberIDs: [])]
                }
            }
        },
        "group-rename": { params in
            try await mapRPCError {
                let groupID = try SessionGroupRPC.groupID(params)
                let name = try SessionGroupRPC.name(params)
                let config = ConfigStore.loadConfig(devRoot: devRoot)
                return try await MainActor.run {
                    let service = SessionGroupService(appState: appState, store: store)
                    let (group, state) = try service.change(config: config) { state, _ in
                        try SessionGroupRPC.mapped { try SessionGroupRules.rename(groupID, to: name, in: &state) }
                    }
                    return ["group": SessionGroupRPC.groupJSON(
                        group, in: state, sessionOrder: appState.sessions.map(\.id))]
                }
            }
        },
        "group-delete": { params in
            try await mapRPCError {
                let groupID = try SessionGroupRPC.groupID(params)
                let config = ConfigStore.loadConfig(devRoot: devRoot)
                return try await MainActor.run {
                    let service = SessionGroupService(appState: appState, store: store)
                    let (ungrouped, _) = try service.change(config: config) { state, _ in
                        try SessionGroupRPC.mapped { try SessionGroupRules.delete(groupID, in: &state) }
                    }
                    return [
                        "deleted": .bool(true),
                        "group_id": .string(groupID.uuidString),
                        "ungrouped": .array(ungrouped.map { .string($0.uuidString) }),
                    ]
                }
            }
        },
        "group-add": { params in
            try await mapRPCError {
                let groupID = try SessionGroupRPC.groupID(params)
                let sessionIDs = try SessionGroupRPC.sessionIDs(params)
                let config = ConfigStore.loadConfig(devRoot: devRoot)
                return try await MainActor.run {
                    let service = SessionGroupService(appState: appState, store: store)
                    let (_, state) = try service.change(config: config) { state, sessions in
                        try SessionGroupRPC.mapped {
                            try SessionGroupRules.add(sessionIDs, to: groupID, sessions: sessions, in: &state)
                        }
                    }
                    guard let group = state.group(groupID) else {
                        throw RPCError.applicationError("Group \(groupID.uuidString) is gone")
                    }
                    return ["group": SessionGroupRPC.groupJSON(
                        group, in: state, sessionOrder: appState.sessions.map(\.id))]
                }
            }
        },
        "group-remove": { params in
            try await mapRPCError {
                let sessionIDs = try SessionGroupRPC.sessionIDs(params)
                let config = ConfigStore.loadConfig(devRoot: devRoot)
                return try await MainActor.run {
                    let service = SessionGroupService(appState: appState, store: store)
                    let (removed, _) = try service.change(config: config) { state, sessions in
                        try SessionGroupRPC.mapped {
                            try SessionGroupRules.remove(sessionIDs, sessions: sessions, in: &state)
                        }
                    }
                    return [
                        "session_ids": .array(sessionIDs.map { .string($0.uuidString) }),
                        "removed": .array(removed.map { .string($0.uuidString) }),
                    ]
                }
            }
        },
    ]
    return handlers
}
