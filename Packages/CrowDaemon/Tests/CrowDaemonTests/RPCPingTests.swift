import CrowIPC
import CrowPersistence
import Foundation
import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import HummingbirdWSClient
import HummingbirdWSTesting
import Testing

@testable import CrowDaemon

/// The web page asks a quiet `/rpc` socket `ping` and takes silence for a dead
/// link (rpc.js, `linkTick`). So crowd must answer while everything else waits:
/// behind a stalled main actor, the page's polls soon hold every permit its
/// connection has. A real loopback server, as in `WebSocketFrameSizeTests`.
@Suite("ping over /rpc", .timeLimit(.minutes(1)))
struct RPCPingTests {
    struct Closed: Error {}

    @Test("is answered while every other call on the connection hangs")
    func answeredWhileHandlersHang() async throws {
        let devRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-ping-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: devRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }
        let temp = try AgentEventHubTests.TempStore()

        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let hang = Task { for await _ in gate {} }
        let router = CommandRouter(handlers: ["hang": { _ in await hang.value; return [:] }])
        let ws = Router(context: CrowWSContext.self)
        RPCWebSocketHandler.mount(
            on: ws, commandRouter: router, eventHub: EventHub(), agentEvents: AgentEventHub(store: temp.store),
            boundHost: "127.0.0.1", sessions: SessionStore(), devRoot: devRoot)
        let app = Application(
            router: Router(context: CrowHTTPContext.self),
            server: .http1WebSocketUpgrade(webSocketRouter: ws),
            configuration: .init(address: .hostname("127.0.0.1", port: 0), serverName: "crowd-test"))

        // More than the dispatcher runs at once (8), fewer than it accepts (64).
        let hanging = 20
        try await app.test(.live) { client in
            try await client.finishConnecting()
            _ = try await client.ws("/rpc", configuration: .init(closeTimeout: .seconds(5))) { inbound, outbound, _ in
                var frames = inbound.messages(maxSize: 1 << 16).makeAsyncIterator()
                func send(_ id: Int, _ method: String) async throws {
                    let data = try JSONEncoder().encode(JSONRPCRequest(id: id, method: method, params: [:]))
                    try await outbound.write(.text(String(decoding: data, as: UTF8.self)))
                }
                func next() async throws -> JSONRPCResponse {
                    guard case .text(let text)? = try await frames.next() else { throw Closed() }
                    return try JSONDecoder().decode(JSONRPCResponse.self, from: Data(text.utf8))
                }
                for id in 1...hanging { try await send(id, "hang") }
                try await send(100, "ping")
                let answer = try await next()
                #expect(answer.id == 100)
                #expect(answer.error == nil)

                open.finish()
                var rest = Set<Int>()
                while rest.count < hanging { rest.insert(try await next().id) }
                #expect(rest == Set(1...hanging))
            }
        }
        await temp.cleanUp()
    }
}
