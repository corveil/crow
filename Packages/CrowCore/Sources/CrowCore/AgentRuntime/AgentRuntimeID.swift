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
/// A block index counts every content block of the model's message (text,
/// thinking and tool use alike) from 0, so the thinking and the text of one
/// message never share an id. Live, it is the `index` the message's stream
/// events carry. Claude Code records a message one block per record, every
/// record repeating the message id, so when the records are read back the
/// index is the number of earlier records with that message id. Both give
/// the same id.
///
/// | Id | Form |
/// |---|---|
/// | tool call, or user message | `item:<harness>:<native id>` |
/// | text or thinking block | `item:<harness>:<message id>#<block index>` |
/// | task list written by a tool call | `item:<harness>:<tool use id>#todo_list` |
/// | component shown by a tool call | `item:<harness>:<tool use id>#component` |
/// | turn | `turn:<harness>:<uuid of the user message that opened it>` |
/// | request | `request:<harness>:<tool use id>` |
///
/// Codex's ids (crow#1870, ADR 0042 decision 6) come from its thread, turn
/// and item ids, which a resume in a new `codex app-server` gives back
/// unchanged. Its item ids come partly from the model (a tool call's call id,
/// a message's response item id), which isn't unique across threads, so the
/// thread id is part of every item id:
///
/// | Id | Form |
/// |---|---|
/// | turn | `turn:codex:<turn id>` |
/// | item (a message, a tool call, reasoning) | `item:codex:<thread id>:<item id>` |
/// | user message Crow sent | `item:codex:<thread id>:<command id>` |
/// | a file change's second file and on | `item:codex:<thread id>:<item id>#<n>` |
/// | a turn's plan | `item:codex:<thread id>:<turn id>#todo_list` |
/// | request | `request:codex:<thread id>:<item id>`, plus `#<approval id>` when Codex sends one |
///
/// A user message Crow sent is named by its command id, which Codex echoes as
/// the item's `clientId`: Crow names the item before Codex does. A message
/// whose turn Codex never started fails in a turn named by that command id.
///
/// OpenCode's ids (crow#2036, ADR 0050) come from its session, message and
/// call ids, which its database keeps across a resume. A message's blocks are
/// counted per kind, as its events number them:
///
/// | Id | Form |
/// |---|---|
/// | turn a message of Crow's opened | `turn:opencode:<command id>` |
/// | turn OpenCode began itself | `turn:opencode:<assistant message id>` |
/// | tool call | `item:opencode:<session id>:<assistant message id>:<call id>` |
/// | a patch's second file and on | `item:opencode:<session id>:<assistant message id>:<call id>#<n>` |
/// | text or reasoning | `item:opencode:<session id>:<assistant message id>#text<n>` or `#reasoning<n>` |
/// | user message Crow sent | `item:opencode:<session id>:<command id>` |
/// | request | `request:opencode:<permission or form id>` |
///
/// An agent over the Agent Client Protocol (crow#2041) names its tool calls
/// and, some of them, its messages. Grok Build's (crow#2042):
///
/// | Id | Form |
/// |---|---|
/// | turn | `turn:grok:<command id>` |
/// | tool call | `item:grok:<session id>:<call id>`, plus `#<n>` for an edit's second file and on |
/// | text or reasoning | `item:grok:<session id>:<turn's id>#text<n>` or `#reasoning<n>`, or `<message id>#…` when it has one |
/// | a turn's task list | `item:grok:<session id>:<turn's id>#todo_list` |
/// | user message Crow sent | `item:grok:<session id>:<command id>` |
/// | request | `request:grok:<session id>:<process start>-<JSON-RPC id>` |
///
/// Antigravity's (crow#2044) are the same with `antigravity` for `grok`, and
/// two more. A turn it began by itself is
/// `turn:antigravity:<process start>-self<n>`, and a subagent whose own call
/// isn't known gets a row under `item:antigravity:<session id>:<its id>#subagent`.
public enum AgentRuntimeID {
    /// The item of a tool call (its native id is the tool use id) or of a
    /// user message (its native id is the message's uuid).
    public static func item(native nativeID: String, harness: AgentRuntimeHarness = .claude) -> String {
        "item:\(harness.rawValue):\(nativeID)"
    }

    /// The item of one text or thinking block of an assistant message.
    /// `blockIndex` is the block's position among all the message's content
    /// blocks, as described above: never a position within one record.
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

    /// The `component` item a `show_component` call shows (crow#1638).
    public static func component(toolUseID: String, harness: AgentRuntimeHarness = .claude) -> String {
        "item:\(harness.rawValue):\(toolUseID)#component"
    }

    /// The turn a user message opened.
    public static func turn(userMessageUUID: String, harness: AgentRuntimeHarness = .claude) -> String {
        "turn:\(harness.rawValue):\(userMessageUUID)"
    }

    /// The runtime request about the tool call `toolUseID`.
    public static func request(toolUseID: String, harness: AgentRuntimeHarness = .claude) -> String {
        "request:\(harness.rawValue):\(toolUseID)"
    }

    /// One file of a change a harness makes to several files at once, which
    /// Crow shows as one `file_change` call per file (Codex's `fileChange`,
    /// crow#1873): the first file's call keeps the change's id, and the rest
    /// add `#<index>`, from 1. A request about the change names the first
    /// file's call and covers every file.
    public static func file(_ firstFileItemID: String, index: Int) -> String {
        index == 0 ? firstFileItemID : "\(firstFileItemID)#\(index)"
    }

    /// Whether `itemID` is a later file (`#<index>`, from 1) of the change
    /// whose first file's call is `firstFileItemID`.
    public static func isOtherFile(_ itemID: String, of firstFileItemID: String) -> Bool {
        guard itemID.hasPrefix(firstFileItemID + "#") else { return false }
        let index = itemID.dropFirst(firstFileItemID.count + 1)
        return !index.isEmpty && !index.hasPrefix("0") && index.allSatisfy { ("0"..."9").contains($0) }
    }

    /// Codex's forms (crow#1870), with the thread in every item id.
    public enum Codex {
        /// A Codex turn.
        public static func turn(turnID: String) -> String {
            "turn:\(AgentRuntimeHarness.codex.rawValue):\(turnID)"
        }

        /// An item of `threadID`: a message, reasoning or a tool call by its
        /// Codex item id, or a user message Crow sent by its command id.
        public static func item(threadID: String, itemID: String) -> String {
            "item:\(AgentRuntimeHarness.codex.rawValue):\(threadID):\(itemID)"
        }

        /// One file of a `fileChange` item, which Crow shows as one call per
        /// file. The first (`index` 0) keeps the item's own id; the rest add
        /// `#<index>`, in the order Codex first named each path.
        public static func file(threadID: String, itemID: String, index: Int) -> String {
            AgentRuntimeID.file(item(threadID: threadID, itemID: itemID), index: index)
        }

        /// The `todo_list` item of a turn's plan (`turn/plan/updated`).
        public static func todoList(threadID: String, turnID: String) -> String {
            "\(item(threadID: threadID, itemID: turnID))#todo_list"
        }

        /// The runtime request about `itemID`, with Codex's approval id when
        /// it sends one (one call can ask more than once).
        public static func request(threadID: String, itemID: String, approvalID: String? = nil) -> String {
            let base = "request:\(AgentRuntimeHarness.codex.rawValue):\(threadID):\(itemID)"
            guard let approvalID, !approvalID.isEmpty else { return base }
            return "\(base)#\(approvalID)"
        }
    }

    /// OpenCode's forms (crow#2036), with the session in every item id: a
    /// subagent is a session of its own.
    public enum OpenCode {
        /// A turn, by the command id of the message that opened it, or by the
        /// first assistant message of one OpenCode began itself.
        public static func turn(nativeID: String) -> String {
            "turn:\(AgentRuntimeHarness.opencode.rawValue):\(nativeID)"
        }

        /// A user message Crow sent, by its command id.
        public static func item(sessionID: String, nativeID: String) -> String {
            "item:\(AgentRuntimeHarness.opencode.rawValue):\(sessionID):\(nativeID)"
        }

        /// A tool call of `messageID`. A patch's later files add `#<n>`
        /// (``AgentRuntimeID/file(_:index:)``).
        public static func call(sessionID: String, messageID: String, callID: String) -> String {
            item(sessionID: sessionID, nativeID: "\(messageID):\(callID)")
        }

        /// The runtime request for one of OpenCode's permissions or forms.
        public static func request(nativeID: String) -> String {
            "request:\(AgentRuntimeHarness.opencode.rawValue):\(nativeID)"
        }
    }
}
