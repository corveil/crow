import CrowCore
import CrowPersistence
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HTTPTypes
import Hummingbird
import NIOCore

/// `GET /.well-known/crow/machine`: this machine's ``CrowPeerDescriptor``, for
/// the operator's other Crows (ADR 0055).
///
/// Exempt from `WebAuthMiddleware`, since a Crow that asks has no cookie, and
/// with or without a web password. It answers only:
/// - while the `machines.tailnet` trial flag is on, or to crowd itself, which
///   checks its own address this way with the flag off too (``SelfCheck``);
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
        build: @escaping @Sendable () -> String = { CrowVersionHeader.current ?? "unknown" },
        selfCheck: SelfCheck = .shared
    ) {
        router.get(RouterPath(CrowPeerDescriptor.path)) { request, context -> Response in
            guard WebAuthGuard.isLoopbackPeer(context.remoteAddress),
                  request.headers[funnelHeader] == nil,
                  selfCheck.isOpen(request.headers[SelfCheck.header])
                    || ConfigStore.loadConfig(devRoot: devRoot).map({ ExperimentFlags.isOn(.machinesTailnet, in: $0) }) == true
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

/// How crowd recognises its own question at the descriptor route: a random
/// value it sends with that one question, good until the answer is in.
///
/// It lets the Tailscale switch (ADR 0056) check by machine id that an address
/// reaches this crowd, without showing the id to anyone else while
/// `machines.tailnet` is off. Whoever the question reaches learns only the
/// value, which opens nothing but the public descriptor.
final class SelfCheck: @unchecked Sendable {
    static let shared = SelfCheck()
    static let header = HTTPField.Name("x-crow-self-check")!

    private let lock = NSLock()
    private var open: Set<String> = []

    func isOpen(_ value: String?) -> Bool {
        guard let value else { return false }
        return lock.withLock { open.contains(value) }
    }

    /// Ask the Crow at `webURL` who it is, as this crowd.
    func ask(_ webURL: String, configuration: URLSessionConfiguration = .ephemeral) async -> PeerProbe.Answer {
        let value = UUID().uuidString
        _ = lock.withLock { open.insert(value) }
        defer { _ = lock.withLock { open.remove(value) } }
        return await PeerProbe.ask(webURL, selfCheck: value, configuration: configuration)
    }
}
