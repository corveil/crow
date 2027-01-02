import CrowEngine
import CrowIPC
import Foundation

/// `machines-builds-get` (`crow machines builds`). `refresh` asks everything
/// again. A read without a secret, like `machines-list` and
/// `machines-peers-get`, whose answers it joins; not exported over MCP.
func makeMachineBuildsRPCHandlers(service: MachineBuildsService?) -> [String: CommandRouter.Handler] {
    [
        "machines-builds-get": { params in
            try await mapRPCError {
                guard let service else { throw RPCError.applicationError("This crowd doesn't compare your machines' builds") }
                switch params["refresh"] {
                case .bool(let refresh)?: return await service.list(refresh: refresh)
                case .null?, nil: return await service.list()
                default: throw RPCError.invalidParams("refresh must be true or false")
                }
            }
        },
    ]
}
