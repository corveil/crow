import Foundation

/// Builds the contract's ids from the harness's own ids.
///
/// The same input always gives the same id, so two runners that see the
/// same conversation (or one runner replaying it after a restart) name every
/// turn, item and request the same way, and a snapshot always replaces its
/// earlier self instead of duplicating it.
///
/// Native ids are used as given, with no case folding or escaping. Readers
/// treat every id as opaque and never parse one.
///
/// | Id | Form |
/// |---|---|
/// | tool call, or user message | `item:<harness>:<native id>` |
/// | text or thinking block | `item:<harness>:<message id>#<block index>` |
/// | task list written by a tool call | `item:<harness>:<tool use id>#todo_list` |
/// | turn | `turn:<harness>:<uuid of the user message that opened it>` |
/// | request | `request:<harness>:<tool use id>` |
public enum AgentRuntimeID {
    /// The item of a tool call (its native id is the tool use id) or of a
    /// user message (its native id is the message's uuid).
    public static func item(native nativeID: String, harness: AgentRuntimeHarness = .claude) -> String {
        "item:\(harness.rawValue):\(nativeID)"
    }

    /// The item of one text or thinking block of an assistant message.
    /// `blockIndex` is the block's position in the message's content.
    public static func block(
        messageID: String, blockIndex: Int, harness: AgentRuntimeHarness = .claude
    ) -> String {
        "item:\(harness.rawValue):\(messageID)#\(blockIndex)"
    }

    /// The `todo_list` item a task-list tool call writes. Later updates to
    /// the same list keep the id of the call that started it.
    public static func todoList(toolUseID: String, harness: AgentRuntimeHarness = .claude) -> String {
        "item:\(harness.rawValue):\(toolUseID)#todo_list"
    }

    /// The turn a user message opened.
    public static func turn(userMessageUUID: String, harness: AgentRuntimeHarness = .claude) -> String {
        "turn:\(harness.rawValue):\(userMessageUUID)"
    }

    /// The runtime request about the tool call `toolUseID`.
    public static func request(toolUseID: String, harness: AgentRuntimeHarness = .claude) -> String {
        "request:\(harness.rawValue):\(toolUseID)"
    }
}
