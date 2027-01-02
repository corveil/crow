import CrowEngine
import CrowIPC
import CrowUpdate
import Foundation

/// `crow update status`, `start` and `rollback` (ADR 0056). The two writes are
/// local-only on `/rpc`, and none is exported over MCP.
func makeUpdateHandlers(service: UpdateService?) -> [String: CommandRouter.Handler] {
    @Sendable func live() throws -> UpdateService {
        guard let service else { throw RPCError.applicationError("This crowd can't update itself") }
        return service
    }
    @Sendable func text(_ params: [String: JSONValue], _ key: String) throws -> String? {
        switch params[key] {
        case nil, .null?: return nil
        case .string(let value)? where !value.trimmingCharacters(in: .whitespaces).isEmpty:
            return value.trimmingCharacters(in: .whitespaces)
        default: throw RPCError.invalidParams("\(key) must be text")
        }
    }
    @Sendable func started(_ record: UpdateRecord, _ service: UpdateService) async -> [String: JSONValue] {
        var answer = await service.status()
        answer["id"] = .string(record.id)
        return answer
    }
    return [
        "update-get": { _ in try await live().status() },
        "update-start": { params in
            try await mapRPCError {
                let service = try live()
                let commit = try text(params, "commit"), directory = try text(params, "build")
                guard commit == nil || directory == nil else { throw RPCError.invalidParams("Give commit or build, not both") }
                if let directory, !directory.hasPrefix("/") { throw RPCError.invalidParams("build must be an absolute path") }
                do { return await started(try await service.start(commit: commit, directory: directory), service) } catch let error as UpdateError {
                    throw RPCError.applicationError(error.message)
                }
            }
        },
        "update-rollback": { _ in
            try await mapRPCError {
                let service = try live()
                do { return await started(try await service.rollBack(), service) } catch let error as UpdateError {
                    throw RPCError.applicationError(error.message)
                }
            }
        },
    ]
}
