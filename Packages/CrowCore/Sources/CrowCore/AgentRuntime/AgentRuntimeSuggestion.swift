import Foundation

/// `suggestion.updated` (crow#1734): the harness's guess at the operator's
/// next message, made after a turn ends. Claude Code sends one when the
/// Agent SDK's `promptSuggestions` option is on, and skips turns of its own
/// (the first, one after an API error, plan mode, near a plan's usage limit).
///
/// A suggestion holds until the next `turn.started` or `session.started`: a
/// new turn (the operator sent something, `/clear` included) or a runner
/// starting the conversation again makes it stale. The status row keeps the
/// latest one (``AgentSessionStatus/promptSuggestion``), so a reload still
/// shows it. A reader never sends one without the operator accepting it.
public struct AgentRuntimeSuggestion: Sendable, Equatable, Codable {
    /// The suggested message, never empty. A producer cuts it to
    /// ``AgentRuntimeSuggestion/maxTextLength`` characters at most.
    public var text: String
    /// The turn the suggestion follows, when the producer knows it.
    public var turnID: String?

    /// The longest `text` the contract allows.
    public static let maxTextLength = 4096

    public init(text: String, turnID: String? = nil) {
        self.text = text
        self.turnID = turnID
    }

    private enum CodingKeys: String, CodingKey {
        case text
        case turnID = "turn_id"
    }
}
