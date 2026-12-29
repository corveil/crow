import Foundation
#if canImport(Speech) && compiler(>=6.2)
import AVFoundation
import CoreMedia
import Speech
#endif

/// One thing said in a recording, and when, in seconds from its start.
struct SpeechSegment: Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String
}

/// Why a recording has no transcript, in a sentence for the page.
struct RecordingUnreadable: LocalizedError, Equatable {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

extension SpeechToText {
    /// What is said in a recording on disk (crow#2069), in order, on this Mac.
    /// Reads what AVFoundation does: MP4 and MOV, not WebM. The audio is
    /// decoded as it is needed, so a long recording isn't held in memory.
    static func transcribe(file: URL, locale: Locale) async throws -> [SpeechSegment] {
        try requireAvailable()
        #if canImport(Speech) && compiler(>=6.2)
        guard #available(macOS 26, *) else { return [] }  // `requireAvailable` threw
        guard file.pathExtension.lowercased() != "webm" else {
            throw RecordingUnreadable("Crow can’t read the sound of a WebM video. Use MP4 or MOV.")
        }
        let tracks: [AVAssetTrack]
        do {
            tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio)
        } catch {
            throw RecordingUnreadable("The video couldn’t be read: it may be damaged or cut short.")
        }
        guard !tracks.isEmpty else { throw RecordingUnreadable("The video has no sound.") }
        let audio: AVAudioFile
        do {
            audio = try AVAudioFile(forReading: file)
        } catch {
            throw RecordingUnreadable("The video’s sound couldn’t be read.")
        }
        guard audio.length > 0 else { throw RecordingUnreadable("The video has no sound.") }

        let ready = try await readyLocale(for: locale)
        let transcriber = SpeechTranscriber(
            locale: ready, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let results = Task {
            var segments: [SpeechSegment] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                segments.append(SpeechSegment(
                    start: result.range.start.seconds, end: result.range.end.seconds, text: text))
            }
            return segments
        }
        do {
            if let last = try await analyzer.analyzeSequence(from: audio) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await results.value
        } catch {
            // Ends `results` too, which would otherwise wait for more words.
            await analyzer.cancelAndFinishNow()
            results.cancel()
            throw error
        }
        #else
        return []
        #endif
    }
}
