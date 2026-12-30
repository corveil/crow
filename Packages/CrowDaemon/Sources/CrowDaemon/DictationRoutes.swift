import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

/// Dictation into New (crow#2068). The page records and sends the samples here,
/// and gets the words back. The audio stays in memory for the one request.
///
///   - `GET /dictation?locale=en-US`: `{available, needs_download}`, or
///     `{available: false, reason}` where this machine, or this language, can't.
///   - `POST /dictation?locale=en-US`: a body of ``SpeechToText/sampleRate``
///     Hz mono 16-bit samples; `{text}`, or `{error}`.
///
/// Both sit behind `WebAuthMiddleware`. The write side also needs a same-origin
/// request, as uploads do.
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
