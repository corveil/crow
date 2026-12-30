import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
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
    }
}
