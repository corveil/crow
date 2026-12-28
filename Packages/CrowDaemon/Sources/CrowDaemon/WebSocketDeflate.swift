import CompressNIO
import CrowCore
import HummingbirdWebSocket
import HummingbirdWSCompression
import NIOWebSocket

/// permessage-deflate (RFC 7692) for crowd's WebSockets.
///
/// Hummingbird's extension does the work. This wraps it for two things its
/// options don't offer:
///
/// - **What crowd sends is compressed only where the caller says so**
///   (``compressing``). `/rpc` turns it on for each frame except the replies
///   named in ``uncompressedMethods``. `/terminal` never does. RFC 7692 decides
///   compression per message, so a connection may mix both, and an
///   uncompressed frame never enters the compression window.
/// - **An over-limit message still closes with 1009.** A frame that inflates
///   past the ceiling is stopped at the ceiling, so a decompression bomb costs
///   a bounded buffer. Hummingbird's own error for that closes with 1011,
///   which the web client can't tell from a crash. It names 1009 to the
///   operator as "too large" (CROW-956).
enum WebSocketDeflate {
    /// Whether the frame being written may be compressed. Off unless the
    /// writer turns it on around its `outbound.write`.
    @TaskLocal static var compressing = false

    /// `/rpc` replies that are never compressed, because they carry or sit
    /// next to a credential.
    ///
    /// Compressing a secret together with text an outsider can influence (an
    /// issue title) lets someone who sees only the encrypted sizes test
    /// guesses at the secret (CRIME, BREACH). `localOnlyRPCMethods` holds
    /// every method whose reply can carry one (`gateway-get --reveal`,
    /// `mcp-token-mint`). A remote peer is refused those already, so this is a
    /// second line. The Claude and AWS sign-in links hold a one-time sign-in state
    /// or code and do go to remote peers.
    ///
    /// This covers what crowd sends. The browser decides what it compresses, so a
    /// request that carries a secret (a pasted sign-in code) may be compressed.
    static func mayCompressReply(to method: String) -> Bool {
        !uncompressedMethods.contains(method)
    }

    static let uncompressedMethods = ParityLedger.localOnlyRPCMethods.union([
        ClaudeAuthRPC.loginStartMethod, ClaudeAuthRPC.loginCodeMethod, AWSSignInRPC.loginStartMethod,
    ])

    /// The extension for `WebSocketServerConfiguration`. `maxMessageSize` is
    /// the largest inflated frame accepted, the same number as `maxFrameSize`.
    static func factory(maxMessageSize: Int) -> WebSocketExtensionFactory {
        // One byte over, because the inflater reports a buffer filled to the
        // last byte as an overflow, and a message of exactly the limit is
        // allowed. NIO rounds buffers up to a power of two, so the inflater can
        // stop as late as twice this. `Wrapped` holds the exact line.
        let base = WebSocketExtensionFactory.perMessageDeflate(
            compressionLevel: compressionLevel, maxDecompressedFrameSize: maxMessageSize + 1)
        return WebSocketExtensionFactory { Builder(base: base.build(), maxMessageSize: maxMessageSize) }
    }

    static let compressionLevel = 6

    private struct Builder: WebSocketExtensionBuilder {
        static let name = "permessage-deflate"
        let base: any WebSocketExtensionBuilder
        let maxMessageSize: Int

        func clientRequestHeader() -> String { base.clientRequestHeader() }
        func serverReponseHeader(to request: WebSocketExtensionHTTPParameters) -> String? {
            base.serverReponseHeader(to: request)
        }
        func serverExtension(from request: WebSocketExtensionHTTPParameters) throws -> (any WebSocketExtension)? {
            try base.serverExtension(from: request).map { Wrapped(base: $0, maxMessageSize: maxMessageSize) }
        }
        func clientExtension(from response: WebSocketExtensionHTTPParameters) throws -> (any WebSocketExtension)? {
            try base.clientExtension(from: response)
        }
    }

    private struct Wrapped: WebSocketExtension {
        let base: any WebSocketExtension
        let maxMessageSize: Int
        var name: String { base.name }
        var reservedBits: WebSocketFrame.ReservedBits { base.reservedBits }

        func processReceivedFrame(
            _ frame: WebSocketFrame, context: WebSocketExtensionContext
        ) async throws -> WebSocketFrame {
            // `invalidFrameLength` is the error WSCore maps to close code 1009.
            let inflated: WebSocketFrame
            do {
                inflated = try await base.processReceivedFrame(frame, context: context)
            } catch let error as CompressNIOError where error == .bufferOverflow {
                throw NIOWebSocketError.invalidFrameLength
            }
            guard inflated.data.readableBytes <= maxMessageSize else {
                throw NIOWebSocketError.invalidFrameLength
            }
            return inflated
        }

        func processFrameToSend(
            _ frame: WebSocketFrame, context: WebSocketExtensionContext
        ) async throws -> WebSocketFrame {
            guard WebSocketDeflate.compressing else { return frame }
            return try await base.processFrameToSend(frame, context: context)
        }

        func shutdown() async { await base.shutdown() }
    }
}
