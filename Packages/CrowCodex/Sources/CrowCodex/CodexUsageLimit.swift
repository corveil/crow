import CrowCore
import Foundation

/// Recognizes Codex stopping at its account's usage limit (CROW-1541).
///
/// Captured from codex-cli 0.166.0 in a scratch `CODEX_HOME` against a local
/// server that answers `/v1/responses` with Codex's own 429
/// `{"error":{"type":"usage_limit_reached",…}}`:
///
/// - **Rollout (structured, preferred).** The failed turn ends with
///   `event_msg` `task_complete` carrying
///   `error: {message, codex_error_info: "usage_limit_exceeded"}`. The
///   `token_count` just before it carries `rate_limits.primary` /
///   `.secondary` with `used_percent` and `resets_at` (epoch seconds), so the
///   exhausted window gives an exact reset time. No `Stop` hook fires on that
///   turn (only `UserPromptSubmit`), which is why the card never left its
///   previous state.
/// - **Pane (fallback).** The TUI draws the same message as an error cell,
///   `■ You’ve hit your usage limit. … or try again at 6:06 PM.`, at column 0,
///   wrapped at the pane width with unindented continuation lines. The first
///   time it fires, an "Approaching rate limits" picker follows whose
///   highlighted answer is "Switch to <cheaper model>": a pasted prompt's Enter
///   picks it, which is how auto-respond prompts were lost.
///
/// The reset time in the message is Codex's `format_retry_timestamp`, in local
/// time: `%-I:%M %p` when the reset is the same day, otherwise
/// `%b %-d<st|nd|rd|th>, %Y %-I:%M %p`. Without a reset time Codex says
/// "Try again later."
public enum CodexUsageLimit {

    /// `codex_error_info` value Codex records for a usage-limit failure.
    public static let errorCode = "usage_limit_exceeded"

    // MARK: - Rollout

    /// What the tail of a rollout says about the latest turn.
    public struct RolloutState: Equatable, Sendable {
        public enum Phase: Equatable, Sendable {
            /// No turn event in the tail.
            case unknown
            /// A turn started and hasn't ended.
            case active
            /// The latest turn ended without a usage-limit error.
            case completed
            /// The latest turn ended at the usage limit.
            case usageLimited(AgentUsageLimit)
        }

        public var phase: Phase
        /// When the latest turn started, if the tail has its `task_started`.
        public var turnStartedAt: Date?
        /// When the latest turn event (start or end) was written.
        public var lastEventAt: Date?

        public init(phase: Phase, turnStartedAt: Date? = nil, lastEventAt: Date? = nil) {
            self.phase = phase
            self.turnStartedAt = turnStartedAt
            self.lastEventAt = lastEventAt
        }

        public var usageLimit: AgentUsageLimit? {
            if case .usageLimited(let limit) = phase { return limit }
            return nil
        }
    }

    /// Read the turn state from the last lines of a rollout. `tail` may start
    /// mid-line (a byte-range read); a line that doesn't parse is skipped.
    public static func rolloutState(
        tail: String, timeZone: TimeZone = .current
    ) -> RolloutState {
        var state = RolloutState(phase: .unknown)
        // Reset time of the windows the latest `token_count` reported as
        // exhausted, within the current turn.
        var exhaustedResetAt: Date?
        for line in tail.split(whereSeparator: \.isNewline) {
            guard line.contains("\"event_msg\""),
                  let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "event_msg",
                  let payload = object["payload"] as? [String: Any],
                  let kind = payload["type"] as? String else { continue }
            let at = (object["timestamp"] as? String).flatMap(parseTimestamp)
            switch kind {
            case "task_started":
                state = RolloutState(phase: .active, turnStartedAt: at, lastEventAt: at)
                exhaustedResetAt = nil
            case "token_count":
                if let limits = payload["rate_limits"] as? [String: Any] {
                    exhaustedResetAt = exhaustedReset(limits)
                }
            case "task_complete", "error":
                let error = kind == "error" ? payload : payload["error"] as? [String: Any]
                if let error, isUsageLimitError(error["codex_error_info"]) {
                    let message = error["message"] as? String
                    let detectedAt = at ?? state.turnStartedAt ?? Date()
                    let resetsAt = exhaustedResetAt.flatMap { $0 > detectedAt ? $0 : nil }
                        ?? message.flatMap {
                            resetTime(inMessage: $0, reference: detectedAt, timeZone: timeZone)
                        }
                    let limit = AgentUsageLimit(
                        detectedAt: detectedAt, resetsAt: resetsAt, message: message,
                        source: .transcript,
                        turnID: payload["turn_id"] as? String)
                    state.phase = .usageLimited(limit)
                    state.lastEventAt = at
                } else if kind == "task_complete", state.usageLimit == nil {
                    // A turn that already hit the limit stays limited even if
                    // a later build ends it with a bare `task_complete` after
                    // an `error` event.
                    state.phase = .completed
                    state.lastEventAt = at
                }
            case "turn_aborted":
                state.phase = .completed
                state.lastEventAt = at
            default:
                continue
            }
        }
        return state
    }

    /// `codex_error_info` is a bare string for unit variants
    /// (`"usage_limit_exceeded"`) and a one-key object for variants with data
    /// (`{"http_connection_failed":{…}}`). Accept both shapes.
    static func isUsageLimitError(_ info: Any?) -> Bool {
        if let code = info as? String { return code == errorCode }
        if let object = info as? [String: Any] { return object[errorCode] != nil }
        return false
    }

    /// The latest reset among the windows at 100%, or nil if none is.
    static func exhaustedReset(_ limits: [String: Any]) -> Date? {
        let resets = ["primary", "secondary"].compactMap { key -> Date? in
            guard let window = limits[key] as? [String: Any],
                  let used = (window["used_percent"] as? NSNumber)?.doubleValue, used >= 100,
                  let epoch = (window["resets_at"] as? NSNumber)?.doubleValue, epoch > 0
            else { return nil }
            return Date(timeIntervalSince1970: epoch)
        }
        return resets.max()
    }

    private static func parseTimestamp(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        return ISO8601DateFormatter().date(from: raw)
    }

    // MARK: - Reset time

    /// The reset time in a Codex usage-limit message, in `timeZone`.
    ///
    /// A bare time (`6:06 PM`) is on `reference`'s day, rolled to the next day
    /// when that time of day isn't after `reference` (a limit always resets
    /// after it was hit). A dated time (`Dec 3rd, 2026 6:06 PM`) is taken as
    /// written. Nil for "try again later" or anything that doesn't parse.
    public static func resetTime(
        inMessage message: String, reference: Date, timeZone: TimeZone = .current
    ) -> Date? {
        let flat = normalize(message)
        guard let range = flat.range(of: "try again at ", options: .caseInsensitive) else {
            return nil
        }
        var rest = String(flat[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        while rest.hasSuffix(".") { rest.removeLast() }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        if let (hour, minute) = parseClock(rest) {
            var parts = calendar.dateComponents([.year, .month, .day], from: reference)
            parts.hour = hour
            parts.minute = minute
            guard var date = calendar.date(from: parts) else { return nil }
            if date <= reference {
                guard let next = calendar.date(byAdding: .day, value: 1, to: date) else { return nil }
                date = next
            }
            return date
        }

        // `Dec 3rd, 2026 6:06 PM`
        let pieces = rest.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard pieces.count == 5,
              let month = monthNumber(pieces[0]),
              pieces[1].hasSuffix(","),
              let day = Int(pieces[1].dropLast().trimmingCharacters(in: .letters)),
              (1...31).contains(day),
              let year = Int(pieces[2]),
              let (hour, minute) = parseClock(pieces[3] + " " + pieces[4])
        else { return nil }
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute))
    }

    /// `h:mm AM` / `h:mm PM` → 24-hour (hour, minute).
    private static func parseClock(_ text: String) -> (Int, Int)? {
        let parts = text.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let meridiem = parts[1].uppercased()
        guard meridiem == "AM" || meridiem == "PM" else { return nil }
        let clock = parts[0].split(separator: ":")
        guard clock.count == 2, clock[1].count == 2,
              let hour = Int(clock[0]), let minute = Int(clock[1]),
              (1...12).contains(hour), (0...59).contains(minute) else { return nil }
        let hour24 = (hour % 12) + (meridiem == "PM" ? 12 : 0)
        return (hour24, minute)
    }

    private static func monthNumber(_ abbreviation: String) -> Int? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun",
                      "jul", "aug", "sep", "oct", "nov", "dec"]
        return months.firstIndex(of: abbreviation.lowercased()).map { $0 + 1 }
    }

    /// Curly apostrophes to straight, whitespace runs (including a wrapped
    /// pane's line breaks) to one space.
    static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: - Pane

    /// The banner's first words, after ``normalize(_:)``.
    static let bannerText = "You've hit your usage limit"
    /// Codex's error-cell glyph.
    static let errorGlyph = "■ "

    /// The usage limit shown in a Codex pane, or nil.
    ///
    /// Anchored to the TUI's error cell, not to any mention of a usage limit:
    /// the banner must be a column-0 `■ You’ve hit your usage limit` line (an
    /// agent reply is drawn as `• …` and a prompt as `› …`, with indented
    /// continuations, so neither can produce that line), and nothing after it
    /// may be a later turn: no agent output (`• `), no second error cell, and
    /// at most one `› ` line (the composer, or the picker's highlighted row).
    /// `observedAt` anchors a bare reset time.
    public static func paneLimit(
        screen: String, observedAt: Date, timeZone: TimeZone = .current
    ) -> AgentUsageLimit? {
        let lines = screen.components(separatedBy: "\n")
        guard let start = lines.lastIndex(where: isBannerLine) else { return nil }

        // The cell's wrapped continuation: unindented, non-blank lines.
        var end = start + 1
        while end < lines.count, isContinuation(lines[end]) { end += 1 }
        let message = normalize(
            lines[start..<end].joined(separator: " ")
                .replacingOccurrences(of: errorGlyph, with: ""))

        var promptRows = 0
        for line in lines[end...] {
            if line.hasPrefix("• ") || line.hasPrefix(errorGlyph) { return nil }
            if line.hasPrefix("› ") || line == "›" {
                promptRows += 1
                if promptRows > 1 { return nil }
            }
        }
        return AgentUsageLimit(
            detectedAt: observedAt,
            resetsAt: resetTime(inMessage: message, reference: observedAt, timeZone: timeZone),
            message: message,
            source: .pane)
    }

    private static func isBannerLine(_ line: String) -> Bool {
        guard line.hasPrefix(errorGlyph) else { return false }
        return normalize(String(line.dropFirst(errorGlyph.count))).hasPrefix(bannerText)
    }

    private static func isContinuation(_ line: String) -> Bool {
        guard let first = line.first, !first.isWhitespace else { return false }
        return !line.hasPrefix("› ") && !line.hasPrefix("• ") && !line.hasPrefix(errorGlyph)
            && !line.hasPrefix("⚠")
    }

    /// Whether Codex's "Approaching rate limits" picker is open. Its
    /// highlighted row switches the model, so Crow presses Esc ("esc back",
    /// which keeps the current model) before it types anything.
    public static func isRateLimitPicker(screen: String) -> Bool {
        let lines = screen.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.contains("Approaching rate limits")
            && lines.contains(where: { $0.contains("Keep current model") })
    }
}
