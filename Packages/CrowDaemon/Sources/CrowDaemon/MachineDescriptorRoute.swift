import CrowCore
import CrowPersistence
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

/// `GET /.well-known/crow/machine`: this machine's ``CrowPeerDescriptor``, for
/// the operator's other Crows (ADR 0055).
///
/// Exempt from `WebAuthMiddleware`, since a Crow that asks has no cookie, and
/// with or without a web password. It answers only:
/// - while the `machines.tailnet` trial flag is on;
/// - to this machine or a proxy on it. Another host that connects directly is
///   refused, as everywhere else in crowd;
/// - when the request didn't come from the public internet through Tailscale
///   Funnel, which marks each such request.
///
/// Anything else gets the 404 a crowd without this route gives.
enum MachineDescriptorRoute {
    static let funnelHeader = HTTPField.Name("tailscale-funnel-request")!

    static func mount(
        on router: Router<CrowHTTPContext>,
        devRoot: String,
        identity: MachineIdentityStore = .shared,
        defaultLabel: @escaping @Sendable () -> String = { MachineHost.shortHostName() },
        build: @escaping @Sendable () -> String = { CrowVersionHeader.current ?? "unknown" }
    ) {
        router.get(RouterPath(CrowPeerDescriptor.path)) { request, context -> Response in
            guard WebAuthGuard.isLoopbackPeer(context.remoteAddress),
                  request.headers[funnelHeader] == nil,
                  let config = ConfigStore.loadConfig(devRoot: devRoot),
                  ExperimentFlags.isOn(.machinesTailnet, in: config)
            else { return Response(status: .notFound) }
            let record = identity.current()
            let descriptor = CrowPeerDescriptor(
                machineID: record.machineID,
                label: MachineIdentity.effectiveLabel(record, defaultLabel: defaultLabel()), build: build())
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return Response(
                status: .ok,
                headers: [.contentType: "application/json; charset=utf-8", .cacheControl: "no-store"],
                body: .init(byteBuffer: ByteBuffer(bytes: try encoder.encode(descriptor))))
        }
    }
}
