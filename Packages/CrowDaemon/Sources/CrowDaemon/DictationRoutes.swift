import CrowPersistence
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdWebSocket
import NIOCore

/// Dictation into New (crow#2068). The page records and sends the samples here,
/// and gets the words back. The audio stays in memory for the one request.
///
///   - `GET /dictation?locale=en-US`: `{available, needs_download}`, or
///     `{available: false, reason}` where this machine, or this language, can't.
///   - `POST /dictation?locale=en-US`: a body of ``SpeechToText/sampleRate``
///     Hz mono 16-bit samples; `{text}`, or `{error}`.
///
///   - `/dictation/live?locale=en-US`, a WebSocket: the same samples in binary
///     messages as they are spoken, and `{text}` back, all the words so far,
///     each time they change. It closes where it can't, without saying why: the
///     page shows a preview with it and sends the whole recording to `POST`.
///
/// The first two sit behind `WebAuthMiddleware`, and the socket checks the same
/// itself. It and the write side also need a same-origin request, as uploads do.
enum DictationRoutes {
    /// Twice the page's limit (dictation.js): five minutes of samples is 9.6 MB,
    /// and its clock runs late in a background tab.
    static let maxBytes = 20 * 1024 * 1024

    /// What transcribes, so tests need no Speech framework.
    struct Engine: Sendable {
        var needsDownload: @Sendable (Locale) async throws -> Bool = { try await SpeechToText.needsDownload(locale: $0) }
        var transcribe: @Sendable (Data, Locale) async throws -> String = {
            try await SpeechToText.transcribe(pcm: $0, locale: $1)
        }
        var live: @Sendable (AsyncStream<Data>, Locale, @escaping @Sendable (String) async throws -> Void) async throws -> Void = {
            try await SpeechToText.transcribe(live: $0, locale: $1, heard: $2)
        }
    }

    static func mount(on router: Router<CrowHTTPContext>, boundHost: String, engine: Engine = Engine()) {
        router.get("/dictation") { request, _ -> Response in
            do {
                let download = try await engine.needsDownload(locale(of: request))
                return json(["available": true, "needs_download": download])
            } catch {
                return json(["available": false, "reason": error.localizedDescription])
            }
        }

        router.post("/dictation") { request, context -> Response in
            guard WebSocketOriginGuard.isAllowedOrigin(
                request.headers[.origin],
                boundHost: boundHost,
                forwardedHost: request.headers[HTTPField.Name("x-forwarded-host")!],
                peerIsLoopback: WebAuthGuard.isLoopbackPeer(context.remoteAddress)) else {
                return json(["error": "Not allowed"], status: .forbidden)
            }
            guard let buffer = try? await request.body.collect(upTo: maxBytes) else {
                return json(["error": "The recording is too long"], status: .init(code: 413))
            }
            do {
                let text = try await engine.transcribe(Data(buffer.readableBytesView), locale(of: request))
                return json(["text": text])
            } catch let problem as SpeechToText.Problem {
                let status: HTTPResponse.Status
                switch problem {
                case .badAudio, .unsupportedLanguage: status = .badRequest
                case .unavailable: status = .notImplemented
                case .modelDownload: status = .badGateway
                }
                return json(["error": problem.localizedDescription], status: status)
            } catch {
                return json(["error": error.localizedDescription], status: .internalServerError)
            }
        }
    }

    /// How many can dictate with live words at once; one more gets none.
    private static let liveLimit = TerminalConnectionLimiter(max: 4)

    static func mountLive(
        on router: Router<CrowWSContext>, boundHost: String, sessions: SessionStore, devRoot: String,
        engine: Engine = Engine()
    ) {
        router.ws("/dictation/live") { request, context in
            let originOK = WebSocketOriginGuard.isAllowedOrigin(
                request.headers[.origin],
                boundHost: boundHost,
                forwardedHost: request.headers[HTTPField.Name("x-forwarded-host")!],
                peerIsLoopback: WebAuthGuard.isLoopbackPeer(context.remoteAddress))
            let auth = WebAuthGuard.authorize(
                remoteAddress: context.remoteAddress,
                cookieHeader: request.headers[.cookie],
                forwardedFor: request.headers[HTTPField.Name("x-forwarded-for")!],
                forwardedProto: request.headers[HTTPField.Name("x-forwarded-proto")!],
                configProvider: { ConfigStore.loadConfig(devRoot: devRoot) },
                sessions: sessions)
            return (originOK && auth.isAuthorized) ? .upgrade() : .dontUpgrade
        } onUpgrade: { inbound, outbound, context in
            guard liveLimit.acquire() else { return }
            defer { liveLimit.release() }
            let locale = locale(of: context.request)
            let (samples, feed) = AsyncStream<Data>.makeStream()
            // Whichever ends first ends the other: the page hung up, or the
            // transcriber can't go on.
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    var left = maxBytes
                    do {
                        for try await message in inbound.messages(maxSize: CrowDaemon.maxWebSocketFrameSize) {
                            guard case .binary(let buffer) = message else { continue }
                            left -= buffer.readableBytes
                            guard left >= 0 else { return }
                            feed.yield(Data(buffer.readableBytesView))
                        }
                    } catch {}
                }
                group.addTask {
                    try? await engine.live(samples, locale) { text in
                        let data = try JSONSerialization.data(withJSONObject: ["text": text])
                        try await outbound.write(.text(String(decoding: data, as: UTF8.self)))
                    }
                }
                await group.next()
                feed.finish()
                group.cancelAll()
            }
        }
    }

    /// The language the page asks for, else this machine's.
    private static func locale(of request: Request) -> Locale {
        guard let asked = request.uri.queryParameters["locale"], !asked.isEmpty else { return .current }
        return Locale(identifier: String(asked))
    }

    private static func json(_ dict: [String: Any], status: HTTPResponse.Status = .ok) -> Response {
        let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
        return Response(
            status: status,
            headers: [.contentType: "application/json; charset=utf-8", .cacheControl: "no-store"],
            body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}
