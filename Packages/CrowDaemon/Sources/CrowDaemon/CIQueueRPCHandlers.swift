import CrowCore
import CrowEngine
import CrowIPC
import CrowPersistence
import Foundation

/// The CI queue controller's verbs (crow#1787, experimental): `get-ci-queue`
/// (`crow ci-queue status`), `ci-queue-set` (`crow ci-queue set --enabled`)
/// and `ci-queue-control` (`crow ci-queue hold|release|order|stop|start|ack|
/// relabel|leave|let-run`, and the buttons on the queue's notifications and
/// its Settings → Experimental view).
///
/// Not gated in `RPCWebSocketHandler.localOnlyDenial`: no secrets, and the
/// queue's buttons must work from a phone. Each write changes only labels and
/// branches the queue would change on its own, on session PRs.
func makeCIQueueHandlers(controller: CIQueueController?, devRoot: String) -> [String: CommandRouter.Handler] {
    let handlers: [String: CommandRouter.Handler] = [
        "get-ci-queue": { params in
            let repo = params["repo"]?.stringValue
            guard let controller else {
                // No controller (a test router): report the flag only.
                let enabled = ConfigStore.loadConfig(devRoot: devRoot)?.ciQueue.enabled ?? false
                return ["enabled": .bool(enabled), "repos": .array([]), "ignored": .array([]),
                        "decisions": .array([])]
            }
            let status = await MainActor.run { controller.statusJSON(repo: repo) }
            guard case .object(let object) = status else { return [:] }
            return object
        },
        "ci-queue-set": { params in
            try await mapRPCError {
                guard let enabled = try SettingsRPC.patchBool(params, "enabled") else {
                    throw RPCError.invalidParams("Nothing to set — provide enabled (true or false)")
                }
                try mutateConfig(devRoot: devRoot) { $0.ciQueue.enabled = enabled }
                if let controller {
                    // Act on the change now rather than at the next poll.
                    Task { await controller.tick() }
                }
                CrowLog.automation("ci-queue: set enabled=\(enabled)")
                return ["ci_queue": .object(["enabled": .bool(enabled)]), "restart_required": .bool(false)]
            }
        },
        "ci-queue-control": { params in
            try await mapRPCError {
                guard let controller else {
                    throw RPCError.applicationError("The CI queue controller isn't running in this crowd")
                }
                guard let actionName = params["action"]?.stringValue,
                      let action = CIQueueController.Action(rawValue: actionName) else {
                    let known = CIQueueController.Action.allCases.map(\.rawValue).joined(separator: ", ")
                    throw RPCError.invalidParams("action must be one of: \(known)")
                }
                guard let repo = params["repo"]?.stringValue, !repo.isEmpty else {
                    throw RPCError.invalidParams("repo (owner/name) is required")
                }
                let pr: Int?
                switch params["pr"] {
                case .int(let n)?: pr = n
                case .string(let s)?: pr = Int(s.trimmingCharacters(in: CharacterSet(charactersIn: "#")))
                default: pr = nil
                }
                if let pr, pr <= 0 { throw RPCError.invalidParams("pr must be a positive PR number") }
                do {
                    let summary = try await controller.perform(action, repo: repo, pr: pr)
                    return ["ok": .bool(true), "repo": .string(repo.lowercased()), "action": .string(actionName),
                            "pr": pr.map { .int($0) } ?? .null, "summary": .string(summary)]
                } catch let error as CIQueueController.ActionError {
                    throw RPCError.invalidParams(error.description)
                }
            }
        },
    ]
    return handlers
}
