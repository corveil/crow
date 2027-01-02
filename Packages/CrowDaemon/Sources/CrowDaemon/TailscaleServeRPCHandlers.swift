import CrowEngine
import CrowIPC
import Foundation

/// `tailscale-serve-get` and `tailscale-serve-set` (`crow tailscale`).
///
/// The write is local-only on `/rpc`
/// (``RPCWebSocketHandler/localOnlyDenial(for:devRoot:)``); the read is open to
/// a signed-in browser. Neither is exported over MCP.
func makeTailscaleServeHandlers(service: TailscaleServeService?) -> [String: CommandRouter.Handler] {
    @Sendable func needed() throws -> TailscaleServeService {
        guard let service else { throw RPCError.applicationError("This crowd doesn't set up Tailscale") }
        return service
    }
    return [
        "tailscale-serve-get": { params in
            try await mapRPCError {
                let service = try needed()
                switch params["refresh"] {
                case .bool(true)?: await service.refresh()
                case .bool(false)?, .null?, nil: break
                default: throw RPCError.invalidParams("refresh must be true or false")
                }
                return await service.snapshot()
            }
        },
        "tailscale-serve-set": { params in
            try await mapRPCError {
                let service = try needed()
                guard case .bool(let enabled)? = params["enabled"] else {
                    throw RPCError.invalidParams("enabled must be true or false")
                }
                try await service.set(enabled: enabled)
                return await service.snapshot()
            }
        },
    ]
}
