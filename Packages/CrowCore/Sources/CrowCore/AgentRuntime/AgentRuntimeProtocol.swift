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
public enum AgentRuntimeProtocol {
    public static let version = 1
}

/// Size caps a producer applies before it emits an item.
///
/// Over a cap, the producer cuts the value and sets the item's matching
/// `*_truncated` flag, so a reader can tell a cut value from a short one.
public enum AgentRuntimeLimits {
    /// Most bytes of a tool call's `input`, measured as compact UTF-8 JSON.
    public static let maxToolInputBytes = 1_048_576
    /// Most bytes of a tool call's `output_text`, measured as UTF-8.
    public static let maxToolOutputTextBytes = 262_144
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
