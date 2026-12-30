import Foundation

/// How reliably a harness reports that a turn has ended.
public enum AgentTerminalStatusQuality: AgentRuntimeOpenEnum {
    /// Every turn ends with an explicit result.
    case strong
    /// The end is inferred, for example from silence.
    case weak
    /// The harness does not report it.
    case none
    case unknown(String)

    public static let knownCases: [AgentTerminalStatusQuality] = [.strong, .weak, .none]

    public var rawValue: String {
        switch self {
        case .strong: "strong"
        case .weak: "weak"
        case .none: "none"
        case .unknown(let raw): raw
        }
    }
}

/// What a harness can do on the runtime, sent with `session.started` and kept
/// on the status row, so a snapshot carries them too.
///
/// The contract is the same for every harness. These flags say which parts
/// of it a harness fills in, so the UI hides a control the harness cannot
/// honour instead of guessing from the harness's name. Every field is a
/// boolean except `turns.terminal_status_quality`.
///
/// `components` came after v1 (crow#1638) and is optional: a harness that
/// leaves it out, and every `session.started` stored before it, reads as
/// "no components".
public struct AgentRuntimeCapabilities: Sendable, Equatable, Codable {
    public var turns: Turns
    public var streaming: Streaming
    public var tools: Tools
    public var approvals: Approvals
    public var planning: Planning
    public var subagents: Subagents
    public var input: Input
    public var checkpointing: Checkpointing
    public var components: Components?

    public init(
        turns: Turns, streaming: Streaming, tools: Tools, approvals: Approvals,
        planning: Planning, subagents: Subagents, input: Input, checkpointing: Checkpointing,
        components: Components? = nil
    ) {
        self.turns = turns
        self.streaming = streaming
        self.tools = tools
        self.approvals = approvals
        self.planning = planning
        self.subagents = subagents
        self.input = input
        self.checkpointing = checkpointing
        self.components = components
    }

    /// Whether the harness emits `component` items.
    public var showsComponents: Bool { components?.supported == true }

    public struct Turns: Sendable, Equatable, Codable {
        /// A running turn can be interrupted.
        public var supportsInterrupt: Bool
        /// A message sent while a turn runs reaches that turn (steer).
        public var supportsActiveSteering: Bool
        /// A message sent while a turn runs can wait for the next turn (queue).
        public var supportsQueuedMessages: Bool
        public var terminalStatusQuality: AgentTerminalStatusQuality

        public init(
            supportsInterrupt: Bool, supportsActiveSteering: Bool,
            supportsQueuedMessages: Bool, terminalStatusQuality: AgentTerminalStatusQuality
        ) {
            self.supportsInterrupt = supportsInterrupt
            self.supportsActiveSteering = supportsActiveSteering
            self.supportsQueuedMessages = supportsQueuedMessages
            self.terminalStatusQuality = terminalStatusQuality
        }

        private enum CodingKeys: String, CodingKey {
            case supportsInterrupt = "supports_interrupt"
            case supportsActiveSteering = "supports_active_steering"
            case supportsQueuedMessages = "supports_queued_messages"
            case terminalStatusQuality = "terminal_status_quality"
        }
    }

    public struct Streaming: Sendable, Equatable, Codable {
        /// Assistant text arrives as `item.delta` while it is written.
        public var streamsAssistantText: Bool
        /// Thinking arrives as `item.delta` while it is written.
        public var streamsReasoning: Bool

        public init(streamsAssistantText: Bool, streamsReasoning: Bool) {
            self.streamsAssistantText = streamsAssistantText
            self.streamsReasoning = streamsReasoning
        }

        private enum CodingKeys: String, CodingKey {
            case streamsAssistantText = "streams_assistant_text"
            case streamsReasoning = "streams_reasoning"
        }
    }

    public struct Tools: Sendable, Equatable, Codable {
        /// Tool calls carry the harness's own ids, so their item ids are
        /// stable.
        public var exposesToolItemIds: Bool
        /// A tool call is reported when it starts, before its result.
        public var emitsToolStarted: Bool
        /// A tool call is reported again when it ends.
        public var emitsToolCompleted: Bool
        /// A tool call's result text is reported.
        public var emitsToolOutput: Bool

        public init(
            exposesToolItemIds: Bool, emitsToolStarted: Bool, emitsToolCompleted: Bool,
            emitsToolOutput: Bool
        ) {
            self.exposesToolItemIds = exposesToolItemIds
            self.emitsToolStarted = emitsToolStarted
            self.emitsToolCompleted = emitsToolCompleted
            self.emitsToolOutput = emitsToolOutput
        }

        private enum CodingKeys: String, CodingKey {
            case exposesToolItemIds = "exposes_tool_item_ids"
            case emitsToolStarted = "emits_tool_started"
            case emitsToolCompleted = "emits_tool_completed"
            case emitsToolOutput = "emits_tool_output"
        }
    }

    public struct Approvals: Sendable, Equatable, Codable {
        public var supportsCommandApproval: Bool
        public var supportsFileReadApproval: Bool
        public var supportsFileChangeApproval: Bool
        /// An approval can only be answered while the runner that asked is
        /// alive. After a restart it becomes `message` or expires.
        public var approvalCallbacksAreLiveOnly: Bool

        public init(
            supportsCommandApproval: Bool, supportsFileReadApproval: Bool,
            supportsFileChangeApproval: Bool, approvalCallbacksAreLiveOnly: Bool
        ) {
            self.supportsCommandApproval = supportsCommandApproval
            self.supportsFileReadApproval = supportsFileReadApproval
            self.supportsFileChangeApproval = supportsFileChangeApproval
            self.approvalCallbacksAreLiveOnly = approvalCallbacksAreLiveOnly
        }

        private enum CodingKeys: String, CodingKey {
            case supportsCommandApproval = "supports_command_approval"
            case supportsFileReadApproval = "supports_file_read_approval"
            case supportsFileChangeApproval = "supports_file_change_approval"
            case approvalCallbacksAreLiveOnly = "approval_callbacks_are_live_only"
        }
    }

    public struct Planning: Sendable, Equatable, Codable {
        /// The agent's task list arrives as `todo_list` items.
        public var emitsTodoList: Bool
        /// Questions arrive as `user_input` requests answered as data.
        public var supportsStructuredQuestions: Bool
        /// A plan proposed in plan mode arrives as its own item. Not in v1.
        public var emitsProposedPlan: Bool

        public init(emitsTodoList: Bool, supportsStructuredQuestions: Bool, emitsProposedPlan: Bool) {
            self.emitsTodoList = emitsTodoList
            self.supportsStructuredQuestions = supportsStructuredQuestions
            self.emitsProposedPlan = emitsProposedPlan
        }

        private enum CodingKeys: String, CodingKey {
            case emitsTodoList = "emits_todo_list"
            case supportsStructuredQuestions = "supports_structured_questions"
            case emitsProposedPlan = "emits_proposed_plan"
        }
    }

    public struct Subagents: Sendable, Equatable, Codable {
        /// Subagents' own items arrive, under their `task` tool call.
        public var supportsSubagents: Bool
        /// A subagent's start and end are reported on its `task` tool call.
        public var emitsSubagentLifecycle: Bool

        public init(supportsSubagents: Bool, emitsSubagentLifecycle: Bool) {
            self.supportsSubagents = supportsSubagents
            self.emitsSubagentLifecycle = emitsSubagentLifecycle
        }

        private enum CodingKeys: String, CodingKey {
            case supportsSubagents = "supports_subagents"
            case emitsSubagentLifecycle = "emits_subagent_lifecycle"
        }
    }

    public struct Input: Sendable, Equatable, Codable {
        /// Images reach the model as image content, not as a file path in
        /// the text.
        public var imagesAsContentBlocks: Bool

        public init(imagesAsContentBlocks: Bool) {
            self.imagesAsContentBlocks = imagesAsContentBlocks
        }

        private enum CodingKeys: String, CodingKey {
            case imagesAsContentBlocks = "images_as_content_blocks"
        }
    }

    public struct Checkpointing: Sendable, Equatable, Codable {
        /// Turns can be rewound to a checkpoint. Not in v1.
        public var supported: Bool

        public init(supported: Bool) {
            self.supported = supported
        }
    }

    public struct Components: Sendable, Equatable, Codable {
        /// The agent can show the operator rows and buttons (`component`
        /// items), and a button sends its message as an ordinary one.
        public var supported: Bool

        public init(supported: Bool) {
            self.supported = supported
        }
    }
}

extension AgentRuntimeCapabilities {
    /// Claude on Crow's SDK runtime. Everything is on except plan-mode plan
    /// cards and checkpoints, which come after v1. Components came after v1
    /// (crow#1638): the sidecar gives Claude the `show_component` tool.
    public static let claude = AgentRuntimeCapabilities(
        turns: Turns(
            supportsInterrupt: true,
            supportsActiveSteering: true,
            supportsQueuedMessages: true,
            terminalStatusQuality: .strong
        ),
        streaming: Streaming(streamsAssistantText: true, streamsReasoning: true),
        tools: Tools(
            exposesToolItemIds: true,
            emitsToolStarted: true,
            emitsToolCompleted: true,
            emitsToolOutput: true
        ),
        approvals: Approvals(
            supportsCommandApproval: true,
            supportsFileReadApproval: true,
            supportsFileChangeApproval: true,
            approvalCallbacksAreLiveOnly: true
        ),
        planning: Planning(
            emitsTodoList: true,
            supportsStructuredQuestions: true,
            emitsProposedPlan: false
        ),
        subagents: Subagents(supportsSubagents: true, emitsSubagentLifecycle: true),
        input: Input(imagesAsContentBlocks: true),
        checkpointing: Checkpointing(supported: false),
        components: Components(supported: true)
    )

    /// Codex on Crow's SDK runtime, through `codex app-server` (crow#1868,
    /// epic crow#1866). The runner's Codex producer (crow#1870, crow#1871)
    /// fills these in. On:
    /// - interrupt (`turn/interrupt`), steering (`turn/steer`), and queued
    ///   messages: Codex has no queue of its own, so the runner holds one
    ///   and starts it with `turn/start` once the running turn completes;
    /// - streamed text and reasoning (Codex's item deltas);
    /// - tool calls under Codex's own item ids, reported when they start and
    ///   when they complete, with their output;
    /// - command and file-change approvals, which the runner answers while it
    ///   lives (a server request waits on the answer);
    /// - the plan as a task list, and questions (`requestUserInput`);
    /// - subagents, and images sent as content.
    ///
    /// Off: file-read approvals (Codex reads inside its sandbox without
    /// asking), plan cards (crow#1639), checkpoints (crow#1637), and
    /// components (no `show_component` tool for Codex yet).
    ///
    /// The probe ADR (crow#1867) confirms these against an installed Codex.
    /// A value the producer can't honour is turned off here and in the
    /// runner's copy together.
    public static let codex = AgentRuntimeCapabilities(
        turns: Turns(
            supportsInterrupt: true,
            supportsActiveSteering: true,
            supportsQueuedMessages: true,
            terminalStatusQuality: .strong
        ),
        streaming: Streaming(streamsAssistantText: true, streamsReasoning: true),
        tools: Tools(
            exposesToolItemIds: true,
            emitsToolStarted: true,
            emitsToolCompleted: true,
            emitsToolOutput: true
        ),
        approvals: Approvals(
            supportsCommandApproval: true,
            supportsFileReadApproval: false,
            supportsFileChangeApproval: true,
            approvalCallbacksAreLiveOnly: true
        ),
        planning: Planning(
            emitsTodoList: true,
            supportsStructuredQuestions: true,
            emitsProposedPlan: false
        ),
        subagents: Subagents(supportsSubagents: true, emitsSubagentLifecycle: true),
        input: Input(imagesAsContentBlocks: true),
        checkpointing: Checkpointing(supported: false),
        components: Components(supported: false)
    )

    /// OpenCode 2 on Crow's SDK runtime, through a server of the session's own
    /// (crow#2036, ADR 0050). The runner's OpenCode producer fills these in,
    /// and its goldens (`opencode-*.json`) come from a real OpenCode. On:
    /// - interrupt and steering, and queued messages: the runner holds the
    ///   queue, and only a steer goes to OpenCode's own inbox;
    /// - streamed text and reasoning, and tool calls under OpenCode's call
    ///   ids, with their output;
    /// - command, file-change and file-read approvals (a read outside the
    ///   project asks), answered while the runner lives;
    /// - questions, subagents, and images sent as content.
    ///
    /// Off: the task list (OpenCode's own is off unless its user turns it on,
    /// and then shows as any other tool), plan cards (crow#1639), checkpoints
    /// (crow#1637), and components (no `show_component` tool for it yet).
    public static let opencode = AgentRuntimeCapabilities(
        turns: Turns(
            supportsInterrupt: true,
            supportsActiveSteering: true,
            supportsQueuedMessages: true,
            terminalStatusQuality: .strong
        ),
        streaming: Streaming(streamsAssistantText: true, streamsReasoning: true),
        tools: Tools(
            exposesToolItemIds: true,
            emitsToolStarted: true,
            emitsToolCompleted: true,
            emitsToolOutput: true
        ),
        approvals: Approvals(
            supportsCommandApproval: true,
            supportsFileReadApproval: true,
            supportsFileChangeApproval: true,
            approvalCallbacksAreLiveOnly: true
        ),
        planning: Planning(
            emitsTodoList: false,
            supportsStructuredQuestions: true,
            emitsProposedPlan: false
        ),
        subagents: Subagents(supportsSubagents: true, emitsSubagentLifecycle: true),
        input: Input(imagesAsContentBlocks: true),
        checkpointing: Checkpointing(supported: false),
        components: Components(supported: false)
    )

    /// Grok Build on Crow's SDK runtime, through a `grok agent stdio` of the
    /// session's own, over the Agent Client Protocol (crow#2042, ADR 0050).
    /// Its goldens (`grok-*.json`) come from recordings of a real one. On, as
    /// for OpenCode, and also the task list, which Grok sends as ACP's plan.
    /// Steering uses Grok's own request: a version that doesn't know it gets
    /// `supports_active_steering: false` in a second `session.started`.
    ///
    /// Off: file-read approvals (Grok reads without asking), plan cards
    /// (crow#1639), checkpoints (crow#1637), and components.
    public static let grok = AgentRuntimeCapabilities(
        turns: Turns(
            supportsInterrupt: true,
            supportsActiveSteering: true,
            supportsQueuedMessages: true,
            terminalStatusQuality: .strong
        ),
        streaming: Streaming(streamsAssistantText: true, streamsReasoning: true),
        tools: Tools(
            exposesToolItemIds: true,
            emitsToolStarted: true,
            emitsToolCompleted: true,
            emitsToolOutput: true
        ),
        approvals: Approvals(
            supportsCommandApproval: true,
            supportsFileReadApproval: false,
            supportsFileChangeApproval: true,
            approvalCallbacksAreLiveOnly: true
        ),
        planning: Planning(
            emitsTodoList: true,
            supportsStructuredQuestions: true,
            emitsProposedPlan: false
        ),
        subagents: Subagents(supportsSubagents: true, emitsSubagentLifecycle: true),
        input: Input(imagesAsContentBlocks: true),
        checkpointing: Checkpointing(supported: false),
        components: Components(supported: false)
    )

    /// Antigravity on Crow's SDK runtime, through an `agy acp` of the session's
    /// own, over the Agent Client Protocol (crow#2044, ADR 0050). Its goldens
    /// (`antigravity-*.json`) come from recordings of a real one. On, as for
    /// OpenCode, and also file-read approvals.
    ///
    /// Off: reasoning and the task list, which `agy` doesn't send; a
    /// subagent's end, which it doesn't report; plan cards (crow#1639),
    /// checkpoints (crow#1637), and components. A turn's end is `weak`: `agy`
    /// starts turns by itself and doesn't say when one is over.
    public static let antigravity = AgentRuntimeCapabilities(
        turns: Turns(
            supportsInterrupt: true,
            supportsActiveSteering: true,
            supportsQueuedMessages: true,
            terminalStatusQuality: .weak
        ),
        streaming: Streaming(streamsAssistantText: true, streamsReasoning: false),
        tools: Tools(
            exposesToolItemIds: true,
            emitsToolStarted: true,
            emitsToolCompleted: true,
            emitsToolOutput: true
        ),
        approvals: Approvals(
            supportsCommandApproval: true,
            supportsFileReadApproval: true,
            supportsFileChangeApproval: true,
            approvalCallbacksAreLiveOnly: true
        ),
        planning: Planning(
            emitsTodoList: false,
            supportsStructuredQuestions: true,
            emitsProposedPlan: false
        ),
        subagents: Subagents(supportsSubagents: true, emitsSubagentLifecycle: false),
        input: Input(imagesAsContentBlocks: true),
        checkpointing: Checkpointing(supported: false),
        components: Components(supported: false)
    )

    /// This build's set for a known harness, or nil for one it doesn't know.
    /// What a runner sends in `session.started` wins over it: the set here is
    /// what this build's runner sends.
    public static func known(for harness: AgentRuntimeHarness) -> AgentRuntimeCapabilities? {
        switch harness {
        case .claude: .claude
        case .codex: .codex
        case .opencode: .opencode
        case .grok: .grok
        case .antigravity: .antigravity
        case .unknown: nil
        }
    }
}
