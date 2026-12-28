import CrowCore
import Foundation

/// One event to store, with the id that makes storing it idempotent.
public struct AgentEventInput: Sendable, Equatable {
    /// Unique across the store. A runner's event is `<runner_id>:<runner_seq>`
    /// (`eventID(runnerID:runnerSeq:)`); an event crowd makes itself picks its
    /// own (for example `crowd:<uuid>`).
    public var eventID: String
    /// The runner that emitted the event, so the store can tell a resend
    /// from a new event and answer `lastEventID(runnerID:)`. Nil for events
    /// crowd makes itself.
    public var runnerID: String?
    public var event: AgentRuntimeEvent

    public init(eventID: String, runnerID: String? = nil, event: AgentRuntimeEvent) {
        self.eventID = eventID
        self.runnerID = runnerID
        self.event = event
    }

    /// `<runner_id>:<runner_seq>`, a runner event's id.
    public static func eventID(runnerID: String, runnerSeq: Int64) -> String {
        "\(runnerID):\(runnerSeq)"
    }
}

/// The command a batch of events answers, so a retried command is applied
/// once.
public struct AgentCommand: Sendable, Equatable {
    /// Unique across the store; the caller's retry reuses it.
    public var id: String
    /// What the command was (`send`, `respond`, `interrupt`, …), for readers.
    public var type: String
    public var sessionID: UUID

    public init(id: String, type: String, sessionID: UUID) {
        self.id = id
        self.type = type
        self.sessionID = sessionID
    }
}

/// How a command was received.
public enum AgentCommandReceiptStatus: String, Sendable, Equatable, Codable {
    case accepted
    case rejected
}

/// The record of a command id: whether it was applied, and to what.
public struct AgentCommandReceipt: Sendable, Equatable, Codable {
    public var commandID: String
    public var sessionID: UUID
    public var commandType: String
    public var acceptedAt: Date
    /// The session's high-water `session_seq` once the command's events were
    /// stored. Nil for a rejected command.
    public var resultSessionSeq: Int64?
    public var status: AgentCommandReceiptStatus
    /// Why a rejected command was rejected.
    public var error: String?

    public init(
        commandID: String, sessionID: UUID, commandType: String, acceptedAt: Date,
        resultSessionSeq: Int64?, status: AgentCommandReceiptStatus, error: String?
    ) {
        self.commandID = commandID
        self.sessionID = sessionID
        self.commandType = commandType
        self.acceptedAt = acceptedAt
        self.resultSessionSeq = resultSessionSeq
        self.status = status
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case commandID = "command_id"
        case sessionID = "session_id"
        case commandType = "command_type"
        case acceptedAt = "accepted_at"
        case resultSessionSeq = "result_session_seq"
        case status
        case error
    }
}

/// An event as stored: its id, the command it answered, and the event with
/// `seq` and `session_seq` set.
public struct AgentStoredEvent: Sendable, Equatable {
    public var eventID: String
    public var commandID: String?
    public var event: AgentRuntimeEvent

    public init(eventID: String, commandID: String? = nil, event: AgentRuntimeEvent) {
        self.eventID = eventID
        self.commandID = commandID
        self.event = event
    }

    /// The event's dense per-session sequence.
    public var sessionSeq: Int64 { event.sessionSeq ?? 0 }
}

/// What one `append` did.
public struct AgentAppendResult: Sendable, Equatable {
    public var sessionID: UUID
    /// The events this call stored, in order, with their sequences.
    public var stored: [AgentStoredEvent]
    /// Event ids skipped because they were already stored.
    public var duplicateEventIDs: [String]
    /// Set when the command id already had an accepted receipt: nothing was
    /// written, and this is the earlier result.
    public var replayedReceipt: AgentCommandReceipt?
    /// The command's result: the session's high-water once its events were
    /// stored (for a replay, the earlier one).
    public var resultSessionSeq: Int64
    /// The session's newest `session_seq` after this call.
    public var highWater: Int64
    /// The status row after this call.
    public var status: AgentSessionStatus

    public init(
        sessionID: UUID, stored: [AgentStoredEvent], duplicateEventIDs: [String],
        replayedReceipt: AgentCommandReceipt?, resultSessionSeq: Int64, highWater: Int64,
        status: AgentSessionStatus
    ) {
        self.sessionID = sessionID
        self.stored = stored
        self.duplicateEventIDs = duplicateEventIDs
        self.replayedReceipt = replayedReceipt
        self.resultSessionSeq = resultSessionSeq
        self.highWater = highWater
        self.status = status
    }

    /// Every event id the caller can stop resending: stored now, or before.
    public var acknowledgedEventIDs: [String] {
        stored.map(\.eventID) + duplicateEventIDs
    }
}

/// One committed batch, as `committedBatches()` publishes it. Only a batch
/// that stored at least one event is published.
public struct AgentCommittedBatch: Sendable, Equatable {
    public var sessionID: UUID
    public var commandID: String?
    /// The stored events, in `session_seq` order.
    public var events: [AgentStoredEvent]
    public var highWater: Int64
    /// The status row as of this batch.
    public var status: AgentSessionStatus
}

/// A page of a session's events.
public struct AgentEventPage: Sendable, Equatable {
    /// The events after the cursor, in `session_seq` order. Empty when
    /// `snapshotRequired`.
    public var events: [AgentRuntimeEvent]
    /// The session's newest `session_seq`.
    public var highWater: Int64
    /// The newest `session_seq` pruned from the log; 0 before any pruning.
    public var prunedThrough: Int64
    /// True when the cursor is older than `prunedThrough`: the events after
    /// it are partly gone, so the reader takes a snapshot instead.
    public var snapshotRequired: Bool
    /// True when more events follow the page.
    public var hasMore: Bool
}

/// A session's state, read from the projections in one transaction.
public struct AgentSessionSnapshot: Sendable, Equatable {
    public var sessionID: UUID
    /// Nil when the session has no events.
    public var status: AgentSessionStatus?
    /// Pending requests, the one the status row names first.
    public var openRequests: [AgentRuntimeRequest]
    /// The newest items before `beforeOrdinal`, oldest first: the thread's
    /// own (`threadID`), or every thread's when it is nil.
    public var items: [AgentItemProjection]
    /// The turns those items belong to, oldest first.
    public var turns: [AgentTurnProjection]
    /// True when older items exist; page with the first item's ordinal.
    public var hasMoreBefore: Bool
    /// The high-water `session_seq` the projections reflect, read in the
    /// same transaction: replay or subscribe from here.
    public var snapshotSessionSeq: Int64
    public var prunedThrough: Int64
    /// The main conversation's most recently updated task list, wherever it
    /// sits, so a reader shows the current list without paging back to it:
    /// a list keeps the ordinal of the call that started it, however late it
    /// was last updated (crow#1628). Only on the newest page (no
    /// `beforeOrdinal`); nil when the session has none.
    public var taskList: AgentItemProjection? = nil
    /// The tasks (crow#1695) a reader of this page needs, oldest first: every
    /// live one, and each ended one that an item in the page launched or a
    /// turn in the page names as its `cause` (crow#1698). Their
    /// `task.updated` events may be long gone from the replay window.
    public var tasks: [AgentRuntimeTask] = []
    /// The thread the page is of (crow#1732): `main` for the main
    /// conversation, or a subagent's thread, named by the item id of the
    /// task tool call that launched it. Nil for a page of every thread.
    public var threadID: String? = AgentProjection.mainThreadID
    /// Each open request's tool call and the calls above it, up to the main
    /// conversation, oldest first (crow#1732): what a subagent asks to run,
    /// and which subagent asks, wherever they sit. A thread's page holds its
    /// own items only, so a subagent's call is never in the main one. Read
    /// whether or not `items` holds them; only on the newest page (no
    /// `beforeOrdinal`). Their turns are in `turns`, and the tasks they
    /// launched in `tasks`.
    public var requestItems: [AgentItemProjection] = []
    /// How many files a change has, by its first call's item id, for each
    /// open request about a change too large for `requestItems` to hold
    /// every file of (crow#1873): a reader counts the files it can't show.
    public var requestFileCounts: [String: Int] = [:]
    /// The input and output tokens every turn of the session used, read from
    /// all its turns, not just the page's (crow#1873): the SDK view's header
    /// shows the session's tokens without paging back to its first turn.
    /// Only on the newest page (no `beforeOrdinal`).
    public var totalTokens: Int64? = nil
    /// The main conversation's items older than the page that are still at
    /// work, oldest first: the active turn's open items, and the calls that
    /// launched a live task. A small first page leaves them out, and a reader
    /// that doesn't hold one can't show it running, nor place its end when
    /// that comes. Only when asked for (`carryOpen`), without those
    /// `requestItems` holds; their turns are in `turns`.
    public var openItems: [AgentItemProjection] = []
}

/// What restart recovery (crow#1625) reads about one session, in one read
/// transaction: enough to settle a turn and requests a dead runner left
/// open, and to decide whether to continue the turn.
public struct AgentRecoveryView: Sendable, Equatable {
    public var sessionID: UUID
    /// Nil when the session has no events.
    public var status: AgentSessionStatus?
    /// The newest turns, newest first.
    public var recentTurns: [AgentTurnProjection]
    /// Every pending request, the one the status row names first.
    public var pendingRequests: [AgentRuntimeRequest]
    /// Every request of the newest turn, whatever its status, oldest first.
    public var latestTurnRequests: [AgentRuntimeRequest]
    /// The active turn's items that are still pending, running or waiting,
    /// by ordinal. Empty when no turn is active.
    public var openItems: [AgentItemProjection]

    public init(
        sessionID: UUID, status: AgentSessionStatus? = nil, recentTurns: [AgentTurnProjection] = [],
        pendingRequests: [AgentRuntimeRequest] = [], latestTurnRequests: [AgentRuntimeRequest] = [],
        openItems: [AgentItemProjection] = []
    ) {
        self.sessionID = sessionID
        self.status = status
        self.recentTurns = recentTurns
        self.pendingRequests = pendingRequests
        self.latestTurnRequests = latestTurnRequests
        self.openItems = openItems
    }

    /// The newest turn, if any.
    public var latestTurn: AgentTurnProjection? { recentTurns.first }
}

/// A session's status row as stored, with its stream marks.
public struct AgentStoredStatusRow: Sendable, Equatable {
    public var status: AgentSessionStatus
    public var highWater: Int64
    public var prunedThrough: Int64
}

/// Everything crowd needs about its SDK sessions after a restart, read from
/// the projections alone in one transaction.
public struct AgentEventStoreColdState: Sendable, Equatable {
    public var rows: [AgentStoredStatusRow]
    /// Pending requests per session, the one the status row names first.
    public var pendingRequests: [UUID: [AgentRuntimeRequest]]
}

/// How long the store keeps what (CROW-1619).
public struct AgentEventRetention: Sendable, Equatable {
    /// Events younger than this are kept.
    public var eventAge: TimeInterval
    /// The newest this many events of a session are kept, however old.
    public var minimumEventsPerSession: Int64
    /// Command receipts younger than this are kept, whether or not their
    /// events were pruned.
    public var receiptAge: TimeInterval

    public init(eventAge: TimeInterval, minimumEventsPerSession: Int64, receiptAge: TimeInterval) {
        self.eventAge = eventAge
        self.minimumEventsPerSession = minimumEventsPerSession
        self.receiptAge = receiptAge
    }

    /// A day of events, at least 2,000 per session, and a week of receipts.
    public static let standard = AgentEventRetention(
        eventAge: 24 * 60 * 60, minimumEventsPerSession: 2_000, receiptAge: 7 * 24 * 60 * 60)
}

/// What one `prune` removed.
public struct AgentPruneReport: Sendable, Equatable {
    public var eventsDeleted: Int = 0
    public var receiptsDeleted: Int = 0
    /// Sessions gone from Crow whose rows were all deleted.
    public var sessionsDeleted: [UUID] = []
    /// The new pruned-through mark of each session whose events were pruned.
    public var prunedThrough: [UUID: Int64] = [:]

    public init() {}
}

/// Why the event store refused or failed.
public enum AgentEventStoreError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The file was written by a newer Crow with a schema this build doesn't know.
    case newerSchema(found: Int, known: Int)
    /// The store was closed.
    case closed
    /// An event in the batch belongs to another session.
    case sessionMismatch(eventID: String, expected: UUID, found: UUID)
    /// An event's contract version is newer than this build's
    /// (`AgentRuntimeProtocol`); the store never interprets one.
    case newerContractVersion(eventID: String, version: Int)
    /// The command's receipt is `rejected`; a retry keeps failing with the
    /// earlier error.
    case commandRejected(commandID: String, error: String)
    /// The command names another session than the batch, or its id already
    /// belongs to a command of another session.
    case commandSessionMismatch(commandID: String)
    /// A stored row could not be decoded or an event encoded.
    case corruptRow(String)
    case sqlite(SQLiteError)

    public var description: String {
        switch self {
        case .newerSchema(let found, let known):
            "agent-runtime.sqlite has schema version \(found); this Crow knows up to \(known)"
        case .closed:
            "the agent event store is closed"
        case .sessionMismatch(let eventID, let expected, let found):
            "event \(eventID) belongs to session \(found), not \(expected)"
        case .newerContractVersion(let eventID, let version):
            "event \(eventID) has contract version \(version), newer than this Crow's \(AgentRuntimeProtocol.version)"
        case .commandRejected(let commandID, let error):
            "command \(commandID) was rejected: \(error)"
        case .commandSessionMismatch(let commandID):
            "command \(commandID) names another session"
        case .corruptRow(let detail):
            "agent event store: \(detail)"
        case .sqlite(let error):
            error.description
        }
    }
}
