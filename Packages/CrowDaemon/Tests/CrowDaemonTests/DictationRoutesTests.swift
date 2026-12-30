import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import HummingbirdWSClient
import HummingbirdWSTesting
import NIOCore
import Testing
@testable import CrowDaemon

/// `/dictation` with a fake transcriber (crow#2068).
@Suite("Dictation HTTP routes")
struct DictationRoutesTests {
    private func makeApp(_ engine: DictationRoutes.Engine) -> some ApplicationProtocol {
        let router = Router(context: CrowHTTPContext.self)
        DictationRoutes.mount(on: router, boundHost: "127.0.0.1", engine: engine)
        return Application(router: router)
    }

    private func object(_ response: TestResponse) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(buffer: response.body)) as? [String: Any])
    }

    private func engine(
        needsDownload: @escaping @Sendable (Locale) async throws -> Bool = { _ in false },
        transcribe: @escaping @Sendable (Data, Locale) async throws -> String = { _, _ in "" }
    ) -> DictationRoutes.Engine {
        .init(needsDownload: needsDownload, transcribe: transcribe)
    }

    private typealias Live = @Sendable (AsyncStream<Data>, Locale, @escaping @Sendable (String) async throws -> Void) async throws -> Void

    /// `/dictation/live` on a loopback server, configured as `crowd` does.
    private func makeLiveApp(_ live: @escaping Live) -> some ApplicationProtocol {
        let router = Router(context: CrowWSContext.self)
        // Never read: a loopback peer needs no config.
        DictationRoutes.mountLive(
            on: router, boundHost: "127.0.0.1", sessions: SessionStore(), devRoot: NSTemporaryDirectory(),
            engine: .init(live: live))
        return Application(
            router: Router(context: CrowHTTPContext.self),
            server: .http1WebSocketUpgrade(
                webSocketRouter: router, configuration: .init(ws: CrowDaemon.webSocketConfiguration)),
            configuration: .init(address: .hostname("127.0.0.1", port: 0), serverName: "crowd-test"))
    }

    private actor Log {
        private(set) var lines: [String] = []
        func add(_ line: String) { lines.append(line) }
    }

    @Test func saysWhetherItCan() async throws {
        try await makeApp(engine(needsDownload: { $0.identifier == "fr-FR" })).test(.router) { client in
            try await client.execute(uri: "/dictation?locale=fr-FR", method: .get) { response in
                let body = try object(response)
                #expect(body["available"] as? Bool == true)
                #expect(body["needs_download"] as? Bool == true)
            }
        }
        try await makeApp(engine(needsDownload: { _ in throw SpeechToText.Problem.unavailable("no Mac") })).test(.router) { client in
            try await client.execute(uri: "/dictation", method: .get) { response in
                #expect(response.status == .ok)
                let body = try object(response)
                #expect(body["available"] as? Bool == false)
                #expect(body["reason"] as? String == "no Mac")
            }
        }
    }

    @Test func transcribesTheBodyInTheAskedLanguage() async throws {
        let app = makeApp(engine(transcribe: { "\($0.count) \($1.identifier)" }))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/dictation?locale=en-GB", method: .post, body: ByteBuffer(bytes: [1, 0, 2, 0])
            ) { response in
                #expect(response.status == .ok)
                let body = try object(response)
                #expect(body["text"] as? String == "4 en-GB")
            }
        }
    }

    @Test(arguments: [
        (SpeechToText.Problem.badAudio, 400), (.unsupportedLanguage("Dutch"), 400),
        (.unavailable("old"), 501), (.modelDownload("offline"), 502),
    ])
    func saysWhyItFailed(_ failure: SpeechToText.Problem, _ code: Int) async throws {
        try await makeApp(engine(transcribe: { _, _ in throw failure })).test(.router) { client in
            try await client.execute(uri: "/dictation", method: .post, body: ByteBuffer(bytes: [1, 0])) { response in
                #expect(response.status.code == code)
                let body = try object(response)
                #expect(body["error"] as? String == failure.localizedDescription)
            }
        }
    }

    @Test func refusesAnotherSiteAndTooMuchAudio() async throws {
        let app = makeApp(engine(transcribe: { _, _ in Issue.record("must not transcribe"); return "" }))
        try await app.test(.router) { client in
            try await client.execute(
                uri: "/dictation", method: .post, headers: [.origin: "https://evil.example"],
                body: ByteBuffer(bytes: [1, 0])
            ) { #expect($0.status == .forbidden) }
            try await client.execute(
                uri: "/dictation", method: .post,
                body: ByteBuffer(repeating: 0, count: DictationRoutes.maxBytes + 2)
            ) { #expect($0.status.code == 413) }
        }
    }

    @Test func emptyOrHalfASampleIsBadAudio() async {
        for bytes in [Data(), Data([1]), Data([1, 0, 2])] {
            await #expect(throws: SpeechToText.Problem.badAudio) {
                try await SpeechToText.transcribe(pcm: bytes, locale: Locale(identifier: "en-US"))
            }
        }
    }

    /// Each message is answered while the page still talks, and hanging up ends
    /// the transcriber.
    @Test(.timeLimit(.minutes(1))) func liveWordsComeWhileTheSocketIsOpen() async throws {
        let log = Log()
        let app = makeLiveApp { samples, locale, heard in
            var bytes = 0
            for await piece in samples {
                bytes += piece.count
                try await heard("\(bytes) \(locale.identifier)")
            }
            await log.add("ended")
        }
        try await app.test(.live) { client in
            try await client.finishConnecting()
            _ = try await client.ws("/dictation/live?locale=en-GB") { inbound, outbound, _ in
                var replies = inbound.messages(maxSize: 1 << 16).makeAsyncIterator()
                for _ in 0..<2 {
                    try await outbound.write(.binary(ByteBuffer(bytes: [1, 0, 2, 0])))
                    if case .text(let text) = try await replies.next() { await log.add(text) }
                }
            }
        }
        #expect(await log.lines == [#"{"text":"4 en-GB"}"#, #"{"text":"8 en-GB"}"#, "ended"])
    }

    @Test(.timeLimit(.minutes(1))) func liveHangsUpWhenItCannot() async throws {
        let app = makeLiveApp { _, _, _ in throw SpeechToText.Problem.unavailable("old") }
        try await app.test(.live) { client in
            try await client.finishConnecting()
            // Returns only because the server closes: nothing is sent.
            _ = try await client.ws("/dictation/live") { inbound, _, _ in
                for try await _ in inbound.messages(maxSize: 1 << 16) { Issue.record("no words were due") }
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func liveRefusesAnotherSite() async throws {
        let app = makeLiveApp { _, _, _ in Issue.record("must not transcribe") }
        try await app.test(.live) { client in
            try await client.finishConnecting()
            await #expect(throws: (any Error).self) {
                _ = try await client.ws(
                    "/dictation/live",
                    configuration: .init(additionalHeaders: [.origin: "https://evil.example"])) { _, _, _ in }
            }
        }
    }

    /// The real transcriber, where this machine has it. Silence has no words;
    /// a language it lacks is refused, not transcribed as another.
    @Test func realTranscriber() async throws {
        guard SpeechToText.unavailableReason == nil else { return }
        await #expect(throws: SpeechToText.Problem.self) {
            _ = try await SpeechToText.needsDownload(locale: Locale(identifier: "nl-NL"))
        }
        // Never download a model from a test.
        let english = Locale(identifier: "en-US")
        guard try await !SpeechToText.needsDownload(locale: english) else { return }
        let silence = Data(count: SpeechToText.sampleRate * 2)
        #expect(try await SpeechToText.transcribe(pcm: silence, locale: english) == "")
        let (samples, feed) = AsyncStream<Data>.makeStream()
        feed.yield(silence)
        feed.finish()
        try await SpeechToText.transcribe(live: samples, locale: english) { #expect($0 == "") }
    }
}
