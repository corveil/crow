import Foundation

// SpeechTranscriber came with the macOS 26 SDK, whose first compiler is Swift
// 6.2. An older toolchain, and Linux, build a crowd that says it can't.
#if canImport(Speech) && compiler(>=6.2)
import AVFoundation
import Speech
#endif

/// Speech to text on the machine crowd runs on (crow#2068), with Apple's
/// `SpeechTranscriber`. No audio leaves the machine, and nothing here writes
/// any to disk. It needs macOS 26 and an Apple silicon Mac, and no permission:
/// the page holds the microphone, crowd only reads samples.
enum SpeechToText {
    /// The samples ``transcribe(pcm:locale:)`` takes: mono, 16-bit
    /// little-endian integers at this rate.
    static let sampleRate = 16_000

    enum Problem: LocalizedError, Equatable {
        /// This machine can't transcribe at all.
        case unavailable(String)
        case unsupportedLanguage(String)
        case modelDownload(String)
        case badAudio

        var errorDescription: String? {
            switch self {
            case .unavailable(let why): return why
            case .unsupportedLanguage(let name): return "macOS can't transcribe \(name) on this machine"
            case .modelDownload(let why): return "The speech model couldn't be downloaded: \(why)"
            case .badAudio: return "The recording is empty or damaged"
            }
        }
    }

    /// Why this machine can't transcribe, or nil when it can.
    static var unavailableReason: String? {
        #if canImport(Speech) && compiler(>=6.2)
        guard #available(macOS 26, *) else {
            return "Speech to text needs macOS 26 on the machine crowd runs on"
        }
        return SpeechTranscriber.isAvailable ? nil : "This Mac can't transcribe speech: that needs Apple silicon"
        #elseif os(macOS)
        return "This crowd was built without speech to text: that needs Xcode 26"
        #else
        return "Speech to text needs a Mac with macOS 26 to run crowd"
        #endif
    }

    /// Throws ``Problem/unavailable(_:)`` where this machine can't transcribe.
    static func requireAvailable() throws {
        if let why = unavailableReason { throw Problem.unavailable(why) }
    }

    /// Whether the first transcription in this language downloads its model.
    static func needsDownload(locale: Locale) async throws -> Bool {
        try requireAvailable()
        #if canImport(Speech) && compiler(>=6.2)
        if #available(macOS 26, *) {
            let supported = try await supportedLocale(for: locale)
            return await !isInstalled(supported)
        }
        #endif
        return false
    }

    /// The words in `pcm`, or "" when there are none. Downloads the language's
    /// model first when macOS doesn't have it.
    static func transcribe(pcm: Data, locale: Locale) async throws -> String {
        guard !pcm.isEmpty, pcm.count % 2 == 0 else { throw Problem.badAudio }
        try requireAvailable()
        #if canImport(Speech) && compiler(>=6.2)
        if #available(macOS 26, *) {
            return try await transcribeOnDevice(pcm: pcm, locale: locale)
        }
        #endif
        return ""
    }

    /// The words in samples that are still being spoken. Calls `heard` with all
    /// of them so far each time they change, about a second behind the speaker,
    /// and returns when `live` ends. The last words may still be corrected by
    /// what follows. It doesn't download a model: it throws where one is missing.
    static func transcribe(
        live: AsyncStream<Data>, locale: Locale, heard: @escaping @Sendable (String) async throws -> Void
    ) async throws {
        try requireAvailable()
        #if canImport(Speech) && compiler(>=6.2)
        if #available(macOS 26, *) {
            try await transcribeOnDevice(live: live, locale: locale, heard: heard)
        }
        #endif
    }
}

#if canImport(Speech) && compiler(>=6.2)
@available(macOS 26, *)
extension SpeechToText {
    /// The transcriber's own locale for what a browser asks for (`en-PH` is
    /// `en_US`). `supportedLocale(equivalentTo:)` also names languages the
    /// transcriber lacks (`nl_NL`), so its answer is checked against the list.
    static func supportedLocale(for locale: Locale) async throws -> Locale {
        if let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale),
           await SpeechTranscriber.supportedLocales.contains(where: { $0.identifier == match.identifier }) {
            return match
        }
        let id = locale.identifier
        throw Problem.unsupportedLanguage(
            Locale(identifier: "en").localizedString(forIdentifier: id) ?? (id.isEmpty ? "this language" : id))
    }

    private static func isInstalled(_ supported: Locale) async -> Bool {
        await SpeechTranscriber.installedLocales.contains { $0.identifier == supported.identifier }
    }

    /// The transcriber's locale for `locale`, with its model on this machine.
    static func readyLocale(for locale: Locale) async throws -> Locale {
        let supported = try await supportedLocale(for: locale)
        if await !isInstalled(supported) {
            let module = SpeechTranscriber(locale: supported, preset: .transcription)
            do {
                try await AssetInventory.assetInstallationRequest(supporting: [module])?.downloadAndInstall()
            } catch {
                throw Problem.modelDownload(error.localizedDescription)
            }
        }
        return supported
    }

    private static func analyzerInput(_ pcm: Data) throws -> AnalyzerInput {
        guard !pcm.isEmpty, pcm.count % 2 == 0, let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate), channels: 1, interleaved: true),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2)),
            let samples = buffer.int16ChannelData else { throw Problem.badAudio }
        buffer.frameLength = buffer.frameCapacity
        // Every Mac is little-endian, as the samples are.
        pcm.withUnsafeBytes { UnsafeMutableRawPointer(samples[0]).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        return AnalyzerInput(buffer: buffer)
    }

    private static func transcribeOnDevice(
        live: AsyncStream<Data>, locale: Locale, heard: @escaping @Sendable (String) async throws -> Void
    ) async throws {
        let supported = try await supportedLocale(for: locale)
        guard await isInstalled(supported) else { throw Problem.unavailable("The speech model isn't downloaded yet") }
        let transcriber = SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
        let words = Task {
            // A result replaces the ones since the last final one.
            var settled = ""
            for try await result in transcriber.results {
                let text = settled + String(result.text.characters)
                if result.isFinal { settled = text }
                try await heard(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            // A damaged piece ends the words there.
            let last = try await analyzer.analyzeSequence(live.map { try analyzerInput($0) })
            if let last, !Task.isCancelled {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            // Without this the results never end, nor does the task reading them.
            await analyzer.cancelAndFinishNow()
            words.cancel()
            throw error
        }
        try await words.value
    }

    private static func transcribeOnDevice(pcm: Data, locale: Locale) async throws -> String {
        let ready = try await readyLocale(for: locale)
        let transcriber = SpeechTranscriber(locale: ready, preset: .transcription)
        let (inputs, feed) = AsyncStream<AnalyzerInput>.makeStream()
        feed.yield(try analyzerInput(pcm))
        feed.finish()

        let words = Task {
            var text = ""
            for try await result in transcriber.results { text += String(result.text.characters) }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            if let last = try await analyzer.analyzeSequence(inputs) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            // Without this the results never end, nor does the task reading them.
            await analyzer.cancelAndFinishNow()
            words.cancel()
            throw error
        }
        return try await words.value
    }
}
#endif
