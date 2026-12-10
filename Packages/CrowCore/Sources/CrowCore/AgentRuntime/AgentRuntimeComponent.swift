import Foundation

/// How a component row's status chip reads (crow#1638).
public enum AgentComponentStatus: AgentRuntimeOpenEnum {
    case ok
    case warn
    case error
    case info
    /// Something still going on, such as a CI run in progress.
    case running
    case unknown(String)

    public static let knownCases: [AgentComponentStatus] = [.ok, .warn, .error, .info, .running]

    public var rawValue: String {
        switch self {
        case .ok: "ok"
        case .warn: "warn"
        case .error: "error"
        case .info: "info"
        case .running: "running"
        case .unknown(let raw): raw
        }
    }
}

/// What the agent showed the operator with Crow's `show_component` tool
/// (`mcp__crow_session_view__show_component`, crow#1638): a titled list of
/// rows, each with an optional status chip and buttons, and buttons for the
/// whole component. A button's `message` is what the operator sends when they
/// press it, as an ordinary message.
///
/// It is structured data and never markup: a reader draws every string as
/// plain text. The sidecar checks it against `AgentRuntimeComponentLimits`
/// before it emits one, and the schema states the same caps.
///
/// A newer component with the same `key` is an update of the older one: a
/// reader shows the newest and marks the older ones as replaced.
public struct AgentRuntimeComponent: Sendable, Equatable, Codable {
    /// Stable across updates of the same component.
    public var key: String
    public var title: String
    public var rows: [Row]
    /// The component's own buttons, below its rows. Left out when none.
    public var buttons: [Button]?

    public init(key: String, title: String, rows: [Row] = [], buttons: [Button]? = nil) {
        self.key = key
        self.title = title
        self.rows = rows
        self.buttons = buttons
    }

    public struct Row: Sendable, Equatable, Codable {
        /// Unique within the component.
        public var id: String
        public var text: String
        public var status: AgentComponentStatus?
        /// Left out when none.
        public var buttons: [Button]?

        public init(id: String, text: String, status: AgentComponentStatus? = nil, buttons: [Button]? = nil) {
            self.id = id
            self.text = text
            self.status = status
            self.buttons = buttons
        }
    }

    public struct Button: Sendable, Equatable, Codable {
        public var label: String
        /// The message the operator sends by pressing the button.
        public var message: String

        public init(label: String, message: String) {
            self.label = label
            self.message = message
        }
    }
}

/// The caps on a component, in Unicode code points and counts. The sidecar
/// enforces them before it emits a `component` item, and `schema.json`
/// states them; a Swift test keeps the two equal.
public enum AgentRuntimeComponentLimits {
    public static let maxKeyLength = 100
    public static let maxTitleLength = 120
    public static let maxRows = 50
    public static let maxRowIDLength = 100
    public static let maxRowTextLength = 300
    /// Per row, and on the component.
    public static let maxButtons = 4
    public static let maxButtonLabelLength = 40
    public static let maxButtonMessageLength = 2000
}
