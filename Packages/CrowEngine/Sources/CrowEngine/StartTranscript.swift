import Foundation

/// The transcript of a video attached in New (crow#2069): a text file crowd
/// writes beside the video, whose words also go in the agent's first message.
///
/// The file's ending is what marks it. An upload can't have it: a stored
/// upload's name keeps one dot, the one before its extension
/// (`Artifacts.sanitizedUploadName`).
public enum StartTranscript {
    static let ending = ".transcript.txt"
    /// The most of one transcript that goes in a message; the file has it all.
    /// Ten minutes of talking is about 10 KB.
    static let maxMessageCharacters = 60_000

    /// `drop-0a1b2c3d-screen.mp4` → `drop-0a1b2c3d-screen.mp4.transcript.txt`.
    public static func fileName(forVideo name: String) -> String { name + ending }

    /// One line per segment, `[1:05] Then the page goes blank.` Empty ones are
    /// left out.
    public static func text(_ segments: [(start: Double, text: String)]) -> String {
        segments.compactMap { segment in
            let words = segment.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return words.isEmpty ? nil : "[\(clock(segment.start))] \(words)"
        }.joined(separator: "\n")
    }

    /// `m:ss`, as a player shows it.
    static func clock(_ seconds: Double) -> String {
        let whole = seconds.isFinite ? max(0, Int(min(seconds, 1e6))) : 0
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }

    /// The part of a first message that carries `file`, or nil when it isn't a
    /// transcript or can't be read; its path is listed with the others anyway.
    static func section(for file: AgentRuntimeAttachment) -> String? {
        guard file.name.hasSuffix(ending),
              let data = FileManager.default.contents(atPath: file.path), !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        let video = file.name.dropLast(ending.count)
        let cut = text.count > maxMessageCharacters
        return "What I say in the attached recording \(video), with the time (minutes:seconds). "
            + "Stills from it are attached too, each named with its time.\n"
            + text.prefix(maxMessageCharacters)
            + (cut ? "\n[The rest is in \(file.path)]" : "")
    }
}
