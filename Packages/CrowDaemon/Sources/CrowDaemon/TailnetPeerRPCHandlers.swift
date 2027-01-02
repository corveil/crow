import CrowEngine
import CrowIPC
import Foundation

/// `machines-peers-get` (`crow machines peers`): the Crows found on Tailscale.
/// `refresh` asks every machine first. It starts nothing and sends no secret,
/// so a signed-in browser may call it; it isn't exported over MCP.
func makeTailnetPeerHandlers(service: TailnetPeerService?) -> [String: CommandRouter.Handler] {
    [
        "machines-peers-get": { params in
            try await mapRPCError {
                guard let service else { throw RPCError.applicationError("This crowd doesn't look for other Crows") }
                switch params["refresh"] {
                case .bool(true)?: await service.refresh()
                case .bool(false)?, .null?, nil: break
                default: throw RPCError.invalidParams("refresh must be true or false")
                }
                return await service.snapshot()
            }
        },
    ]
}
