import Foundation

// The runtime event contract for sessions whose agent runs on Crow's SDK
// runtime instead of in a tmux pane (ADR 0035, CROW-1613).
//
// The sidecar that drives the agent emits these events, crowd stores them and
// folds them into projections, and the SDK view renders them. Every side
// reads the same shape, so the event store, the status derivation, the
// sidecar mapping and the UI can be built in parallel.
//
// Wire rules, the same in every type below:
// - Keys are snake_case.
// - An optional field that has no value is left out. It is never `null`.
// - Readers are tolerant: an unknown event type decodes to
//   `AgentRuntimeEventBody.unknown`, an unknown enum value to that enum's
//   `.unknown`, and an unknown key is ignored. Nothing throws on data from a
//   newer producer.
// - Producers are strict: `Fixtures/AgentRuntime/schema.json` in CrowCore's
//   tests lists every event type, field and enum value of this version, and
//   the sidecar's tests validate what it emits against that schema.

/// The version of the runtime event contract, carried as `v` on every event.
///
/// It goes up only for a change an older reader would misread. Adding an
/// event type, an optional field or an enum value does not bump it, because
/// readers already tolerate those.
///
/// So a reader must not interpret an event whose `v` is above the version it
/// was built with (`AgentRuntimeEvent.isNewerThanThisBuild`): decoding may
/// succeed and still misread it. crowd's event store checks `v` when it takes
/// an event in and rejects a newer one; everything downstream reads stored
/// events and can rely on that.
public enum AgentRuntimeProtocol {
    public static let version = 1
}

/// Size caps a producer applies before it emits an item, and exactly how it
/// cuts a value that is over one.
///
/// Over a cap, the producer cuts the value and sets the item's matching
/// `*_truncated` flag, so a reader can tell a cut value from a short one.
///
/// - `output_text` keeps its start: the longest prefix that fits, ending on
///   a Unicode scalar (code point) boundary.
/// - `input` keeps its shape. Keys, numbers, booleans, nulls and nesting are
///   never removed; only string values are shortened, so a cut `Edit` input
///   is still an object with `file_path`, `old_string` and `new_string`. The
///   producer finds the largest length `L` such that cutting every string
///   value longer than `L` UTF-8 bytes to its longest prefix of at most `L`
///   bytes (on a scalar boundary) makes the input fit, and applies that cut.
///   Short strings stay whole and every long string keeps the same budget.
///   If the input does not fit even with every string empty, it is left out.
/// - `result` is cut exactly like `input`, to its own cap.
///
/// Sizes are UTF-8 bytes. An input's size is its compact JSON as
/// `JSON.stringify` writes it: no whitespace, and strings escape only `"`,
/// `\` and control characters. `cappedToolInput` and `cappedOutputText` are
/// the reference implementation of these rules.
public enum AgentRuntimeLimits {
    /// Most bytes of a tool call's `input`, measured as compact UTF-8 JSON.
    public static let maxToolInputBytes = 1_048_576
    /// Most bytes of a tool call's `output_text`, measured as UTF-8.
    public static let maxToolOutputTextBytes = 262_144
    /// Most bytes of a tool call's `result`, measured as compact UTF-8 JSON.
    /// It is cut like `input` (`cappedToolResult`).
    public static let maxToolResultBytes = 262_144
    /// A tool call's item goes out in one 1 MiB frame, so its `result` gets
    /// at most what the rest of the item leaves below this (measured as
    /// crowd writes it, each `/` escaped), and is left out, flagged, when
    /// not even its structure fits. Adding a result never pushes an item
    /// over a frame; the gap is room for the event around the item.
    public static let maxToolItemBytes = 917_504
    /// Most characters of a running call's `progress`. A longer one is cut
    /// and ends in "…", with no flag: it is a status line, not a value.
    public static let maxToolProgressCharacters = 1_000

    /// `input` cut to fit `maxBytes`, by the rule above. `input` is nil when
    /// even its structure does not fit.
    public static func cappedToolInput(
        _ input: AgentRuntimeJSON, maxBytes: Int = maxToolInputBytes
    ) -> (input: AgentRuntimeJSON?, truncated: Bool) {
        capped(input, maxBytes: maxBytes, keeping: [])
    }

    /// The fields of a `result` that name what it is (its `type`, a path, a
    /// query, a link's `url`): a cut leaves them whole, so a cut result still
    /// matches its shape and describes the same thing.
    public static let wholeResultFields: Set<String> = ["type", "change", "file_path", "edit_mode", "query", "url"]

    /// A tool call's `result` cut to fit `maxBytes`, by the same rule as
    /// `input`, except that `wholeResultFields` are never cut: its shape
    /// stays and only its content strings are cut. nil when even its
    /// structure, with those fields, does not fit.
    public static func cappedToolResult(
        _ result: AgentRuntimeJSON, maxBytes: Int = maxToolResultBytes
    ) -> (result: AgentRuntimeJSON?, truncated: Bool) {
        let cut = capped(result, maxBytes: maxBytes, keeping: wholeResultFields)
        return (cut.input, cut.truncated)
    }

    private static func capped(
        _ input: AgentRuntimeJSON, maxBytes: Int, keeping: Set<String>
    ) -> (input: AgentRuntimeJSON?, truncated: Bool) {
        if compactByteCount(input) <= maxBytes { return (input, false) }
        if compactByteCount(cuttingStrings(of: input, to: 0, keeping: keeping)) > maxBytes { return (nil, true) }
        // The size only grows with `limit`, so search for the largest that fits.
        var low = 0
        var high = longestStringByteCount(input)
        while low < high {
            let mid = (low + high + 1) / 2
            if compactByteCount(cuttingStrings(of: input, to: mid, keeping: keeping)) <= maxBytes {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return (cuttingStrings(of: input, to: low, keeping: keeping), true)
    }

    /// `text` cut to fit `maxBytes`, by the rule above.
    public static func cappedOutputText(
        _ text: String, maxBytes: Int = maxToolOutputTextBytes
    ) -> (text: String, truncated: Bool) {
        if text.utf8.count <= maxBytes { return (text, false) }
        return (prefix(of: text, maxBytes: maxBytes), true)
    }

    /// The UTF-8 size of `value` as compact JSON, as `JSON.stringify` writes it.
    public static func compactByteCount(_ value: AgentRuntimeJSON) -> Int {
        switch value {
        case .null: 4
        case .bool(let flag): flag ? 4 : 5
        case .number(let number): numberText(number).utf8.count
        case .string(let string): stringByteCount(string)
        case .array(let values):
            2 + values.reduce(0) { $0 + compactByteCount($1) } + max(values.count - 1, 0)
        case .object(let fields):
            2 + fields.reduce(0) { $0 + stringByteCount($1.key) + 1 + compactByteCount($1.value) }
                + max(fields.count - 1, 0)
        }
    }

    private static func stringByteCount(_ string: String) -> Int {
        var count = 2
        for byte in string.utf8 {
            switch byte {
            case 0x22, 0x5C, 0x08, 0x09, 0x0A, 0x0C, 0x0D: count += 2
            case 0x00..<0x20: count += 6
            default: count += 1
            }
        }
        return count
    }

    private static func numberText(_ number: Double) -> String {
        if number == number.rounded(), abs(number) < 9_007_199_254_740_992 {
            return String(Int64(number))
        }
        return String(number)
    }

    private static func longestStringByteCount(_ value: AgentRuntimeJSON) -> Int {
        switch value {
        case .string(let string): string.utf8.count
        case .array(let values): values.map(longestStringByteCount).max() ?? 0
        case .object(let fields): fields.values.map(longestStringByteCount).max() ?? 0
        case .null, .bool, .number: 0
        }
    }

    /// Every string cut to `limit` bytes, but a string that is the value of a
    /// field named in `keeping` stays whole.
    private static func cuttingStrings(
        of value: AgentRuntimeJSON, to limit: Int, keeping: Set<String> = []
    ) -> AgentRuntimeJSON {
        switch value {
        case .string(let string): .string(prefix(of: string, maxBytes: limit))
        case .array(let values): .array(values.map { cuttingStrings(of: $0, to: limit, keeping: keeping) })
        case .object(let fields):
            .object(Dictionary(uniqueKeysWithValues: fields.map { key, field in
                if keeping.contains(key), case .string = field { return (key, field) }
                return (key, cuttingStrings(of: field, to: limit, keeping: keeping))
            }))
        case .null, .bool, .number: value
        }
    }

    /// The longest prefix of `string` of at most `maxBytes` UTF-8 bytes that
    /// ends on a Unicode scalar boundary.
    private static func prefix(of string: String, maxBytes: Int) -> String {
        if string.utf8.count <= maxBytes { return string }
        var scalars = String.UnicodeScalarView()
        var count = 0
        for scalar in string.unicodeScalars {
            let width = UTF8.width(scalar)
            if count + width > maxBytes { break }
            count += width
            scalars.append(scalar)
        }
        return String(scalars)
    }
}

/// Any JSON value: a tool call's input, or the payload of an event type this
/// build does not know.
///
/// CrowCore has no dependencies, so it carries its own small JSON type rather
/// than CrowIPC's. Objects compare by key, so key order never matters.
/// Every number is a `Double`.
public enum AgentRuntimeJSON: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AgentRuntimeJSON])
    case object([String: AgentRuntimeJSON])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AgentRuntimeJSON].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: AgentRuntimeJSON].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Not a JSON value."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// The value under `key` when this is an object.
    public subscript(key: String) -> AgentRuntimeJSON? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    /// The string when this is a string.
    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

/// A string enum that keeps values it does not know.
///
/// Every enum in the contract conforms. A value this build does not know
/// decodes to `.unknown(raw)` and encodes back to the same string, so a
/// reader built before a producer added a value neither throws nor loses it.
/// `knownCases` lists the values of this contract version, in the order
/// `schema.json` lists them.
public protocol AgentRuntimeOpenEnum: Sendable, Hashable, Codable {
    /// Every value this contract version defines.
    static var knownCases: [Self] { get }
    /// A value this build does not know, kept as it arrived.
    static func unknown(_ rawValue: String) -> Self
    /// The value as it appears on the wire.
    var rawValue: String { get }
}

extension AgentRuntimeOpenEnum {
    /// The known case whose wire value is `rawValue`, else `.unknown(rawValue)`.
    public init(rawValue: String) {
        self = Self.knownCases.first { $0.rawValue == rawValue } ?? .unknown(rawValue)
    }

    /// False for a value this build does not know.
    public var isKnown: Bool {
        Self.knownCases.contains(self)
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
