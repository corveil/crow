import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

// The SDK session's message queue and attachments (crow#1631).
//
// While a turn runs, the operator can steer a message into it or queue one for
// after it. The queue is crowd's, not the browser's: it lives on the session
// (`Session.agentQueue`), so every browser shows the same entries and a reload
// keeps them. crowd sends the head as the next turn when a turn ends normally.
// Stop, Force stop and a failed turn pause it ("Queue paused"), and nothing
// starts on its own until the operator sends.

/// Files the operator uploaded, by name, resolved inside the session's
/// artifact folder (`$TMPDIR/crow/artifacts/<session>/`).
public enum AgentAttachments {
    public enum Problem: Error, LocalizedError, Equatable {
        /// A separator, `..`, an empty or hidden name, or a link out of the folder.
        case outsideFolder(String)
        case missing(String)

        public var errorDescription: String? {
            switch self {
            case .outsideFolder(let name):
                "Attachment \(name) isn't a file in the session's artifact folder."
            case .missing(let name):
                "Attachment \(name) isn't in the session's artifact folder any more. Attach it again."
            }
        }
    }

    /// The files `names` name, as absolute paths inside `folder` (the
    /// session's artifact folder by default). Refuses a name that could reach
    /// outside it, and one that is missing.
    public static func resolve(
        sessionID: UUID, names: [String], folder: URL? = nil
    ) throws -> [AgentRuntimeAttachment] {
        let dir = (folder ?? ArtifactPaths.dir(sessionID: sessionID)).resolvingSymlinksInPath().standardizedFileURL
        return try names.map { name in
            guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
                  !name.contains("\0") else { throw Problem.outsideFolder(name) }
            let url = dir.appendingPathComponent(name, isDirectory: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                throw Problem.missing(name)
            }
            // A symlink planted in the folder must not lead out of it.
            let real = url.resolvingSymlinksInPath().standardizedFileURL
            guard real.deletingLastPathComponent().path == dir.path else { throw Problem.outsideFolder(name) }
            return AgentRuntimeAttachment(path: real.path, name: name)
        }
    }
}

/// What `sendNow` did.
public enum AgentQueueSendOutcome: Sendable, Equatable {
    /// Sent: into the running turn (`steer`) or as a new turn (`queue`).
    case sent(AgentQueuedMessage, mode: AgentInputMode)
    /// Nothing was queued under that id (sent or removed already): a repeat
    /// is a no-op.
    case notQueued
}

/// The queue of one Crow process. crowd keeps one (on `SessionService`), so
/// the RPCs and the turn-ended callback share its in-flight guard.
@MainActor
public final class AgentMessageQueue {
    public let appState: AppState
    public let store: JSONStore?
    public let router: AgentInputRouter
    private let now: @Sendable () -> Date
    private let newCommandID: @Sendable () -> UUID
    /// Where the uploads are; tests pass a temp folder.
    private let artifactFolder: @Sendable (UUID) -> URL
    /// Entries being sent now: a second send of the same entry is a no-op.
    private var inFlight: Set<UUID> = []

    public init(
        appState: AppState,
        store: JSONStore?,
        router: AgentInputRouter,
        now: @escaping @Sendable () -> Date = { Date() },
        newCommandID: @escaping @Sendable () -> UUID = { UUID() },
        artifactFolder: @escaping @Sendable (UUID) -> URL = { ArtifactPaths.dir(sessionID: $0) }
    ) {
        self.appState = appState
        self.store = store
        self.router = router
        self.now = now
        self.newCommandID = newCommandID
        self.artifactFolder = artifactFolder
    }

    // MARK: - Reading

    public func state(_ sessionID: UUID) -> AgentMessageQueueState {
        appState.sessions.first(where: { $0.id == sessionID })?.agentQueue ?? .empty
    }

    /// The queue as `crow queue list` and the session rows show it.
    public nonisolated static func json(_ state: AgentMessageQueueState, sessionID: UUID? = nil) -> [String: JSONValue] {
        let fmt = ISO8601DateFormatter()
        var o: [String: JSONValue] = [
            "paused": .bool(state.paused),
            "pause_reason": state.pauseReason.map { .string($0) } ?? .null,
            "entries": .array(state.entries.enumerated().map { index, entry in
                .object([
                    "id": .string(entry.id.uuidString.lowercased()),
                    "position": .int(index + 1),
                    "text": .string(entry.text),
                    "attachments": .array(entry.attachments.map { .string($0) }),
                    "queued_at": .string(fmt.string(from: entry.queuedAt)),
                ])
            }),
        ]
        if let sessionID { o["session_id"] = .string(sessionID.uuidString) }
        return o
    }

    /// The `agent_queue` row field: the queue of an SDK session, null for a
    /// terminal one.
    public nonisolated static func field(for session: Session) -> JSONValue {
        guard session.agentRuntime == .sdk else { return .null }
        return .object(json(session.agentQueue ?? .empty))
    }

    /// The `agent_options` row field (crow#1631): the model, effort and
    /// permission mode an SDK session runs with, as chosen (null: Claude
    /// Code's default). Null for a terminal session.
    public nonisolated static func optionsField(for session: Session) -> JSONValue {
        guard session.agentRuntime == .sdk else { return .null }
        return .object([
            "model": session.currentAgentModel.map { .string($0) } ?? .null,
            "effort": session.currentAgentEffort.map { .string($0) } ?? .null,
            "permission_mode": session.agentPermissionMode.map { .string($0) } ?? .null,
        ])
    }

    // MARK: - Writing

    private func mutate(_ sessionID: UUID, _ body: (inout AgentMessageQueueState) -> Void) {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        var queue = appState.sessions[idx].agentQueue ?? .empty
        let before = queue
        body(&queue)
        // An empty queue has nothing to hold: a Stop with nothing queued, or
        // a held queue whose last entry went, leaves no "Queue paused".
        if queue.entries.isEmpty {
            queue.paused = false
            queue.pauseReason = nil
        }
        guard queue != before else { return }
        let stored: AgentMessageQueueState? = queue.isEmpty ? nil : queue
        appState.sessions[idx].agentQueue = stored
        // Every store write also nudges the browsers (`changed`).
        store?.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) { data.sessions[i].agentQueue = stored }
        }
    }

    private func sdkSession(_ sessionID: UUID) throws -> Session {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }) else {
            throw AgentInputError.sessionNotFound
        }
        guard session.agentRuntime == .sdk else {
            throw AgentInputError.terminalSession(name: session.name, verb: "the message queue")
        }
        return session
    }

    /// Queue a message for the next turn. `id` names the entry and is the
    /// command id the caller sent it with: queueing the same id again returns
    /// the entry and adds nothing. With nothing running and nothing held, it
    /// goes at once. The operator queues (`crow send --queue`): a session
    /// whose runner stopped, a completed one left idle, gets a new runner on
    /// the same conversation first, unless the queue is paused and the entry
    /// would wait anyway (crow#1685). An archived session takes none.
    @discardableResult
    /// `origin` is who queued it: the operator, or another Crow session
    /// (crow#1812). The entry keeps it, and is sent as it.
    public func enqueue(
        sessionID: UUID, text: String, attachments: [String] = [], id: UUID, origin: AgentInputOrigin = .operatorSend
    ) async throws -> AgentQueuedMessage {
        let session = try sdkSession(sessionID)
        if let existing = state(sessionID).entries.first(where: { $0.id == id }) { return existing }
        if session.status == .archived { throw AgentInputError.sessionArchived(name: session.name, id: sessionID) }
        let message = AgentInputRouter.runtimeMessage(text) ?? ""
        guard !message.isEmpty || !attachments.isEmpty else { throw AgentInputError.emptyMessage }
        // A bad name is refused now, not when its turn comes.
        do { _ = try AgentAttachments.resolve(sessionID: sessionID, names: attachments, folder: artifactFolder(sessionID)) } catch {
            throw AgentInputError.noRoute(error.localizedDescription)
        }
        if !state(sessionID).paused { try await router.startRunnerForOperator(sessionID: sessionID) }
        // A repeat that arrived while the runner started was queued by then.
        if let existing = state(sessionID).entries.first(where: { $0.id == id }) { return existing }
        let entry = AgentQueuedMessage(
            id: id, text: message, attachments: attachments, queuedAt: now(),
            origin: origin == .operatorSend ? nil : origin.rawValue)
        mutate(sessionID) { $0.entries.append(entry) }
        CrowLog.info("[AgentQueue] queued \(id.uuidString.lowercased()) for SDK session \(sessionID.uuidString) (\(state(sessionID).entries.count) queued)")
        // The operator acted now: a snoozed session wakes now (crow#1828).
        router.noteQueued(sessionID: sessionID, origin: origin)
        await pump(sessionID)
        return entry
    }

    /// Take an entry out: "Remove from queue", and "Edit in the composer",
    /// which puts its text back. Nil when it isn't queued (a repeat). An
    /// entry being sent can't be taken back: it is refused, so its text
    /// doesn't land both in the composer and with the agent.
    @discardableResult
    public func remove(sessionID: UUID, id: UUID) throws -> AgentQueuedMessage? {
        _ = try sdkSession(sessionID)
        guard let entry = state(sessionID).entries.first(where: { $0.id == id }) else { return nil }
        guard !inFlight.contains(id) else { throw AgentInputError.noRoute(Self.beingSent) }
        mutate(sessionID) { $0.entries.removeAll { $0.id == id } }
        return entry
    }

    /// Send an entry now (the head when `id` is nil): steered into the turn
    /// that is running, or as a new turn when none is. The operator sent, so
    /// a paused queue goes on after it.
    public func sendNow(sessionID: UUID, id: UUID?) async throws -> AgentQueueSendOutcome {
        _ = try sdkSession(sessionID)
        let queue = state(sessionID)
        guard let entry = id.map({ id in queue.entries.first { $0.id == id } }) ?? queue.entries.first,
              !inFlight.contains(entry.id) else { return .notQueued }
        let mode: AgentInputMode = router.runnerInfo(sessionID).turnState == "running" ? .steer : .queue
        // Send now is the operator acting now, so it counts as their message.
        try await send(entry, sessionID: sessionID, mode: mode, operatorActedNow: true)
        mutate(sessionID) {
            $0.paused = false
            $0.pauseReason = nil
        }
        return .sent(entry, mode: mode)
    }

    /// Why `remove` refuses an entry that is on its way.
    public nonisolated static let beingSent = "This message is being sent now, so it can't be taken out of the queue."

    /// Stop or Force stop: nothing in the queue starts on its own until the
    /// operator sends. An empty queue isn't held.
    public func hold(sessionID: UUID, reason: String) {
        guard router.isRuntimeSession(sessionID) else { return }
        mutate(sessionID) {
            $0.paused = true
            $0.pauseReason = reason
        }
    }

    /// The operator sent a message of their own: a held queue goes on once
    /// that turn ends.
    public func resume(sessionID: UUID) {
        mutate(sessionID) {
            $0.paused = false
            $0.pauseReason = nil
        }
    }

    /// A turn ended (crowd's supervisor, from `turn.completed`): a completed
    /// one sends the head as the next turn; an interrupted or failed one
    /// holds the queue.
    public func turnEnded(sessionID: UUID, status: String) async {
        switch status {
        case "completed":
            await pump(sessionID)
        case "interrupted":
            hold(sessionID: sessionID, reason: "stopped")  // a no-op when empty
        default:
            hold(sessionID: sessionID, reason: "failed")
        }
    }

    /// Send the head as the next turn, when nothing holds it: the queue isn't
    /// paused, no turn runs, the runner is attached, and no request or usage
    /// limit is in the way. Called whenever any of those may have changed.
    public func pump(_ sessionID: UUID) async {
        let queue = state(sessionID)
        guard !queue.paused, let head = queue.entries.first, !inFlight.contains(head.id),
              router.isRuntimeSession(sessionID),
              router.runnerInfo(sessionID).turnState != "running",
              router.runtimeHold(sessionID: sessionID) == nil else { return }
        do {
            try await send(head, sessionID: sessionID, mode: .queue)
        } catch {
            // Logged by `send`; a refusal paused the queue, anything else is
            // tried again on the next change.
            return
        }
    }

    /// Who an entry goes as: the session that queued it, else the operator.
    nonisolated static func origin(of entry: AgentQueuedMessage) -> AgentInputOrigin {
        entry.origin.flatMap(AgentInputOrigin.init(rawValue:)) == .session ? .session : .operatorSend
    }

    /// Deliver one entry, and take it out of the queue once the runtime has it.
    /// Unless `operatorActedNow` (Send now), the send isn't the operator
    /// acting: they did when they queued it, so it wakes no snoozed session.
    private func send(
        _ entry: AgentQueuedMessage, sessionID: UUID, mode: AgentInputMode, operatorActedNow: Bool = false
    ) async throws {
        inFlight.insert(entry.id)
        defer { inFlight.remove(entry.id) }
        let files: [AgentRuntimeAttachment]
        do {
            files = try AgentAttachments.resolve(
                sessionID: sessionID, names: entry.attachments, folder: artifactFolder(sessionID))
        } catch {
            hold(sessionID: sessionID, reason: error.localizedDescription)
            throw AgentInputError.noRoute(error.localizedDescription)
        }
        do {
            try await router.deliver(
                sessionID: sessionID, text: entry.text, mode: mode, origin: Self.origin(of: entry),
                commandID: entry.commandID, attachments: files, fromQueue: !operatorActedNow)
        } catch AgentInputError.runtimeRefused(let why) {
            // The runner keeps its refusal for this id: the next try gets a
            // new one, and the queue waits for the operator.
            let fresh = newCommandID()
            mutate(sessionID) { queue in
                if let i = queue.entries.firstIndex(where: { $0.id == entry.id }) { queue.entries[i].commandID = fresh }
                queue.paused = true
                queue.pauseReason = why
            }
            CrowLog.info("[AgentQueue] SDK session \(sessionID.uuidString) refused queued \(entry.id.uuidString.lowercased()): \(why)")
            throw AgentInputError.runtimeRefused(why)
        } catch {
            CrowLog.info("[AgentQueue] queued \(entry.id.uuidString.lowercased()) for SDK session \(sessionID.uuidString) not sent yet: \(error.localizedDescription)")
            throw error
        }
        mutate(sessionID) { $0.entries.removeAll { $0.id == entry.id } }
        CrowLog.info("[AgentQueue] sent queued \(entry.id.uuidString.lowercased()) to SDK session \(sessionID.uuidString) (\(mode.rawValue))")
    }
}
