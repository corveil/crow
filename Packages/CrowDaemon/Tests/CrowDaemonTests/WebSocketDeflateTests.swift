import CrowIPC
import Foundation
import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import HummingbirdWSClient
import HummingbirdWSCompression
import HummingbirdWSTesting
import NIOCore
import NIOWebSocket
import Testing

@testable import CrowDaemon

/// permessage-deflate on the production WebSocket configuration
/// (`WebSocketDeflate`), over a real loopback server.
///
/// One at a time, with messages no larger than they need to be: another suite
/// (`fiftyMegabyteVideoStreamsInBoundedChunks`) bounds the whole process's heap
/// while these run.
@Suite("WebSocket compression", .serialized, .timeLimit(.minutes(1)))
struct WebSocketDeflateTests {
    /// What the client saw on the wire, before inflating.
    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(compressed: Bool, bytes: Int)] = []
        func add(_ frame: WebSocketFrame) {
            lock.withLock { seen.append((frame.rsv1, frame.data.readableBytes)) }
        }
        var frames: [(compressed: Bool, bytes: Int)] { lock.withLock { seen } }
    }

    private struct SpyBuilder: WebSocketExtensionBuilder {
        static let name = "permessage-deflate"
        let base: any WebSocketExtensionBuilder
        let wire: Wire
        func clientRequestHeader() -> String { base.clientRequestHeader() }
        func serverReponseHeader(to request: WebSocketExtensionHTTPParameters) -> String? { nil }
        func serverExtension(from request: WebSocketExtensionHTTPParameters) throws -> (any WebSocketExtension)? { nil }
        func clientExtension(from response: WebSocketExtensionHTTPParameters) throws -> (any WebSocketExtension)? {
            try base.clientExtension(from: response).map { Spy(base: $0, wire: wire) }
        }
    }

    private struct Spy: WebSocketExtension {
        let base: any WebSocketExtension
        let wire: Wire
        var name: String { base.name }
        var reservedBits: WebSocketFrame.ReservedBits { base.reservedBits }
        func processReceivedFrame(_ frame: WebSocketFrame, context: WebSocketExtensionContext) async throws -> WebSocketFrame {
            wire.add(frame)
            return try await base.processReceivedFrame(frame, context: context)
        }
        func processFrameToSend(_ frame: WebSocketFrame, context: WebSocketExtensionContext) async throws -> WebSocketFrame {
            try await base.processFrameToSend(frame, context: context)
        }
        func shutdown() async { await base.shutdown() }
    }

    private actor Recorder {
        private(set) var texts: [String] = []
        private(set) var closeCode: WebSocketErrorCode?
        func add(_ text: String) { texts.append(text) }
        func recordClose(_ frame: WebSocketCloseFrame?) { closeCode = frame?.closeCode }
    }

    private static let ceiling = CrowDaemon.maxWebSocketFrameSize

    private func makeApp() -> some ApplicationProtocol {
        let commandRouter = CommandRouter(handlers: [
            "echo-length": { @Sendable params in
                ["length": .int(params["payload"]?.stringValue?.utf8.count ?? -1)]
            },
            "list-tickets": { @Sendable _ in
                ["issues": .array((0..<400).map { .object(["number": .int($0), "title": .string("Ticket \($0)")]) })]
            },
            // Stands in for a reply with a credential in it.
            "mcp-token-mint": { @Sendable _ in ["token": .string(String(repeating: "TESTTEST", count: 200))] },
        ])
        let wsRouter = Router(context: CrowWSContext.self)
        RPCWebSocketHandler.mount(
            on: wsRouter, commandRouter: commandRouter, eventHub: EventHub(),
            agentEvents: AgentEventHub(store: nil), boundHost: "127.0.0.1", sessions: SessionStore(),
            devRoot: NSTemporaryDirectory())
        // Writes as `TerminalWebSocket` does: no opt-in to compression.
        wsRouter.ws("/terminal") { inbound, outbound, _ in
            for try await message in inbound.messages(maxSize: Self.ceiling) {
                guard case .binary(let buffer) = message else { continue }
                try await outbound.write(.text("\(buffer.readableBytes)" + String(repeating: " ", count: 4096)))
                return
            }
        }
        return Application(
            router: Router(context: CrowHTTPContext.self),
            // The configuration `CrowDaemon.run` uses.
            server: .http1WebSocketUpgrade(
                webSocketRouter: wsRouter, configuration: .init(ws: CrowDaemon.webSocketConfiguration)),
            configuration: .init(address: .hostname("127.0.0.1", port: 0), serverName: "crowd-test"))
    }

    /// Sends `messages` one at a time, reading one reply after each.
    private func exchange(
        _ messages: [WebSocketOutboundWriter.OutboundFrame], path: String = "/rpc", deflate: Bool = true,
        wire: Wire = Wire(), into box: Recorder
    ) async throws {
        let factory = WebSocketExtensionFactory {
            SpyBuilder(base: WebSocketExtensionFactory
                .perMessageDeflate(maxDecompressedFrameSize: 2 << 20).build(), wire: wire)
        }
        let config = WebSocketClientConfiguration(
            maxFrameSize: 2 << 20, extensions: deflate ? [factory] : [], closeTimeout: .seconds(5))
        try await makeApp().test(.live) { client in
            try await client.finishConnecting()
            let close = try await client.ws(path, configuration: config) { inbound, outbound, _ in
                var replies = inbound.messages(maxSize: 2 << 20).makeAsyncIterator()
                for message in messages {
                    try await outbound.write(message)
                    guard case .text(let text)? = try await replies.next() else { return }
                    await box.add(text)
                }
            }
            await box.recordClose(close)
        }
    }

    private func rpc(_ id: Int, _ method: String, _ params: [String: JSONValue] = [:]) throws
        -> WebSocketOutboundWriter.OutboundFrame {
        .text(String(decoding: try JSONEncoder().encode(
            JSONRPCRequest(id: id, method: method, params: params)), as: UTF8.self))
    }

    /// A whole `echo-length` request of exactly `bytes` bytes.
    private func request(bytes: Int) throws -> String {
        let empty = #"{"id":1,"jsonrpc":"2.0","method":"echo-length","params":{"payload":""}}"#
        let payload = String(repeating: "x", count: bytes - empty.utf8.count)
        return #"{"id":1,"jsonrpc":"2.0","method":"echo-length","params":{"payload":""# + payload + #""}}"#
    }

    @Test("a board reply is compressed, and unchanged ones stay small")
    func boardRepliesAreCompressed() async throws {
        let wire = Wire(), box = Recorder()
        try await exchange([try rpc(1, "list-tickets"), try rpc(2, "list-tickets")], wire: wire, into: box)
        let texts = await box.texts
        try #require(texts.count == 2 && wire.frames.count >= 2)
        #expect(texts[0].utf8.count > 10_000)
        #expect(wire.frames[0].compressed)
        #expect(wire.frames[0].bytes * 3 < texts[0].utf8.count)
        #expect(texts[1].utf8.count == texts[0].utf8.count)
    }

    @Test("a digest sent over /rpc is answered unchanged")
    func digestOverTheSocket() async throws {
        let box = Recorder()
        try await exchange([try rpc(1, "list-tickets", ["if_digest": .string("")])], into: box)
        let first = try JSONDecoder().decode([String: JSONValue].self, from: Data(try #require(await box.texts.first).utf8))
        let digest = try #require(first["digest"]?.stringValue)
        // A second connection: crowd holds nothing per connection.
        let other = Recorder()
        try await exchange([try rpc(9, "list-tickets", ["if_digest": .string(digest)])], into: other)
        #expect(await other.texts.first
            == #"{"digest":"\#(digest)","id":9,"jsonrpc":"2.0","result":{},"unchanged":true}"#)
    }

    @Test("a reply with a credential is sent uncompressed, between compressed ones")
    func credentialRepliesAreNotCompressed() async throws {
        let wire = Wire(), box = Recorder()
        try await exchange(
            [try rpc(1, "list-tickets"), try rpc(2, "mcp-token-mint"), try rpc(3, "list-tickets")],
            wire: wire, into: box)
        try #require(await box.texts.count == 3)
        #expect(wire.frames.prefix(3).map(\.compressed) == [true, false, true])
        #expect(await box.texts[1].contains("TESTTEST"))
    }

    @Test("the Claude sign-in replies, which do go to remote peers, are never compressed")
    func signInRepliesAreNotCompressed() {
        #expect(!WebSocketDeflate.mayCompressReply(to: "claude-auth-login-start"))
        #expect(!WebSocketDeflate.mayCompressReply(to: "claude-auth-login-code"))
        #expect(WebSocketDeflate.mayCompressReply(to: "list-tickets"))
    }

    @Test("terminal output is not compressed")
    func terminalOutputIsNotCompressed() async throws {
        let wire = Wire(), box = Recorder()
        try await exchange(
            [.binary(ByteBuffer(repeating: 0x61, count: 600 * 1024))], path: "/terminal", wire: wire, into: box)
        #expect(await box.texts.first?.trimmingCharacters(in: .whitespaces) == "\(600 * 1024)")
        #expect(wire.frames.first?.compressed == false)
    }

    @Test("a client without the extension gets plain frames")
    func clientWithoutDeflate() async throws {
        let wire = Wire(), box = Recorder()
        try await exchange([try rpc(1, "list-tickets")], deflate: false, wire: wire, into: box)
        #expect(await box.texts.count == 1)
        #expect(wire.frames.isEmpty, "no extension was negotiated")
    }

    // MARK: - The 1 MiB ceiling (CROW-956), once inflated

    @Test("a compressed message of exactly the ceiling is accepted")
    func compressedMessageAtTheCeiling() async throws {
        let box = Recorder()
        try await exchange([.text(try request(bytes: Self.ceiling))], into: box)
        #expect(await box.texts.count == 1)
        #expect(await box.closeCode != .messageTooLarge)
    }

    /// 2 MiB over is past the inflater's own stop, which NIO's buffer rounding
    /// puts as late as twice the ceiling. The others are caught after it.
    @Test("one byte more closes with 1009, not 1011", arguments: [1, 1024, 2 << 20])
    func compressedMessagePastTheCeiling(extra: Int) async throws {
        // A few KB on the wire, so the frame decoder's own limit never sees it.
        let box = Recorder()
        try await exchange([.text(try request(bytes: Self.ceiling + extra))], into: box)
        #expect(await box.texts.isEmpty, "an over-limit message must not be handled")
        #expect(await box.closeCode == .messageTooLarge)
    }

    /// Each fragment inflates to less than the ceiling; together they pass it.
    @Test("fragments that inflate past the ceiling together close with 1009")
    func compressedFragmentsPastTheCeiling() async throws {
        let text = try request(bytes: Self.ceiling + 1024)
        let box = Recorder()
        let config = WebSocketClientConfiguration(
            maxFrameSize: 256 * 1024, extensions: [.perMessageDeflate(maxDecompressedFrameSize: 1 << 20)],
            closeTimeout: .seconds(5))
        try await makeApp().test(.live) { client in
            try await client.finishConnecting()
            let close = try await client.ws("/rpc", configuration: config) { inbound, outbound, _ in
                try await outbound.writeTextMessage(text)
                for try await message in inbound.messages(maxSize: 1 << 20) {
                    if case .text(let reply) = message { await box.add(reply) }
                    break
                }
            }
            await box.recordClose(close)
        }
        #expect(await box.texts.isEmpty)
        #expect(await box.closeCode == .messageTooLarge)
    }
}
