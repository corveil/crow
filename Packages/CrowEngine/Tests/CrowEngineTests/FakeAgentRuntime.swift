import Foundation
import CrowCore
@testable import CrowEngine

/// A stand-in for crowd's SDK runtime supervisor (crow#1623 tests): records
/// every command, and reports whatever runner state a test sets. Nothing
/// runs.
final class FakeAgentRuntime: AgentRuntimeControl, @unchecked Sendable {
    struct Sent: Equatable {
        var session: UUID
        var text: String
        var mode: AgentRuntimeSendMode
        var commandID: UUID
        var attachments: [AgentRuntimeAttachment] = []
    }

    struct Responded: Equatable {
        var session: UUID
        var requestID: String
        var response: AgentRuntimeResponse
    }

    private let lock = NSLock()
    private var infos: [UUID: AgentRunnerInfo] = [:]
    private var _sent: [Sent] = []
    private var _responded: [Responded] = []
    private var _respondCommandIDs: [String] = []
    private var _interrupts: [UUID] = []
    private var _forceStops: [UUID] = []
    private var _sendError: Error?
    private var _sendRefusals = 0
    private var _lostAcks = 0
    private var _refusedIDs: Set<UUID> = []
    private var _attempts: [UUID] = []
    private var _interruptIDs: [String] = []
    private var _options: [AgentRuntimeOptionsChange] = []
    private var _optionsReceipt = AgentOptionsReceipt(applied: .now)
    private var _catalog: AgentRuntimeCatalog?
    private var _ownCatalog: [UUID: AgentRuntimeCatalog] = [:]
    private var _latestCatalogs: [AgentKind: AgentRuntimeCatalog] = [:]
    private var _onInterrupt: (@Sendable (UUID) async -> Void)?
    private var _interruptError: Error?
    private var _onSend: (@Sendable (UUID) async -> Void)?
    private var _onSetOptions: (@Sendable (UUID, AgentRuntimeOptionsChange) async -> Void)?
    private var _starts: [UUID] = []
    private var _warms: [UUID] = []
    private var _stops: [(session: UUID, reason: String)] = []
    private var _startError: Error?
    private var _startErrorCount: Int?
    private var _stopError: Error?
    private var _attachOnStart = false
    private var _notRunningSends = 0
    private var _taskStops: [TaskStop] = []
    private var _taskStopOutcomes: [AgentTaskStopOutcome]?
    private var _taskStopError: Error?

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var sent: [Sent] { locked { _sent } }
    /// Every `start`, in order.
    var starts: [UUID] { locked { _starts } }
    /// Whether `start` connects a runner, as the supervisor's does (crow#1633
    /// tests). Off, `start` only reports the state a test set.
    var attachOnStart: Bool {
        get { locked { _attachOnStart } }
        set { locked { _attachOnStart = newValue } }
    }
    var responded: [Responded] { locked { _responded } }
    /// The command id each respond carried, in order.
    var respondCommandIDs: [String] { locked { _respondCommandIDs } }
    var interrupts: [UUID] { locked { _interrupts } }
    var forceStops: [UUID] { locked { _forceStops } }
    /// The command id of every `send`, applied, refused or failed.
    var attempts: [UUID] { locked { _attempts } }
    /// The command id of every interrupt and force stop.
    var interruptIDs: [String] { locked { _interruptIDs } }
    /// Every options change, in order.
    var options: [AgentRuntimeOptionsChange] { locked { _options } }
    /// Every `stop` and its reason, in order (crow#1634).
    var stops: [(session: UUID, reason: String)] { locked { _stops } }

    /// One `stopTask` (crow#1697): nil `taskID` stops them all.
    struct TaskStop: Equatable {
        var session: UUID
        var taskID: String?
        var commandID: String
    }

    /// Every `stopTask`, in order.
    var taskStops: [TaskStop] { locked { _taskStops } }

    /// What `stopTask` answers; nil: the named task stopped, or none for all.
    var taskStopOutcomes: [AgentTaskStopOutcome]? {
        get { locked { _taskStopOutcomes } }
        set { locked { _taskStopOutcomes = newValue } }
    }

    /// Every `stopTask` throws this while set, after it is recorded.
    var taskStopError: Error? {
        get { locked { _taskStopError } }
        set { locked { _taskStopError = newValue } }
    }

    /// Every `start` throws this while set.
    var startError: Error? {
        get { locked { _startError } }
        set { locked { _startError = newValue } }
    }

    /// How many more starts throw `startError`; nil: every one.
    var startErrorCount: Int? {
        get { locked { _startErrorCount } }
        set { locked { _startErrorCount = newValue } }
    }

    /// Every `stop` throws this while set, after it is recorded.
    var stopError: Error? {
        get { locked { _stopError } }
        set { locked { _stopError = newValue } }
    }

    /// What `setOptions` answers.
    var optionsReceipt: AgentOptionsReceipt {
        get { locked { _optionsReceipt } }
        set { locked { _optionsReceipt = newValue } }
    }

    /// What reading a runner's catalog (`catalog`) answers; nil: it fails.
    /// A read keeps it as that session's own (`cachedCatalog`), as the
    /// supervisor does.
    var catalogValue: AgentRuntimeCatalog? {
        get { locked { _catalog } }
        set { locked { _catalog = newValue } }
    }

    /// Another Claude Code session's catalog (`latestCatalog(agent:)`).
    var latestCatalogValue: AgentRuntimeCatalog? {
        get { locked { _latestCatalogs[.claudeCode] } }
        set { locked { _latestCatalogs[.claudeCode] = newValue } }
    }

    /// Another session's catalog, per agent (crow#1872).
    func setLatestCatalog(_ catalog: AgentRuntimeCatalog?, agent: AgentKind) {
        locked { _latestCatalogs[agent] = catalog }
    }

    /// Forget every session's own catalog, as after a crowd restart.
    func forgetCatalogs() { locked { _ownCatalog = [:] } }

    /// Runs at the start of `send`, while the message is on its way.
    var onSend: (@Sendable (UUID) async -> Void)? {
        get { locked { _onSend } }
        set { locked { _onSend = newValue } }
    }

    /// Runs inside `interrupt`, before it returns: a turn that ends while
    /// the stop is on its way.
    var onInterrupt: (@Sendable (UUID) async -> Void)? {
        get { locked { _onInterrupt } }
        set { locked { _onInterrupt = newValue } }
    }

    /// `interrupt` and `forceStop` throw this, once recorded, while set.
    var interruptError: Error? {
        get { locked { _interruptError } }
        set { locked { _interruptError = newValue } }
    }

    /// Runs in `setOptions` after it is recorded: what the supervisor keeps
    /// on the session.
    var onSetOptions: (@Sendable (UUID, AgentRuntimeOptionsChange) async -> Void)? {
        get { locked { _onSetOptions } }
        set { locked { _onSetOptions = newValue } }
    }

    /// Every `send` throws this while set.
    var sendError: Error? {
        get { locked { _sendError } }
        set { locked { _sendError = newValue } }
    }

    /// The next `count` sends throw.
    func refuseNextSends(_ count: Int) { locked { _sendRefusals = count } }

    /// The next `count` sends are applied, then fail as a late ack or a
    /// dropped connection does: the message is in, the caller hears an error.
    func loseNextAcks(_ count: Int) { locked { _lostAcks = count } }

    /// The next `count` sends find the runner gone, as when crowd stopped it
    /// between the caller's check and the send (crow#1685): not applied, and
    /// the runner is stopped.
    func stopBeforeNextSends(_ count: Int) { locked { _notRunningSends = count } }

    /// A connected runner, its turn and its open requests. A usage limit it
    /// reported stays, as the supervisor's slot keeps it.
    func attach(_ session: UUID, turn: String = "idle", pending: [String] = []) {
        locked {
            infos[session] = AgentRunnerInfo(
                state: .running, pid: 4242, runnerID: "runner-1", connected: true, protocolVersion: 1,
                turnState: turn, pendingRequests: pending, usageLimit: infos[session]?.usageLimit,
                usageLimitReportedAt: infos[session]?.usageLimitReportedAt)
        }
    }

    /// The usage limit the runner reports, or none. `reportedAt` is its
    /// latest report (nil: the first one, at `detectedAt`).
    func limit(_ session: UUID, _ limit: AgentUsageLimit?, reportedAt: Date? = nil) {
        locked {
            infos[session]?.usageLimit = limit
            infos[session]?.usageLimitReportedAt = limit == nil ? nil : reportedAt
        }
    }

    /// A runner on its way up: for the operator's typing, or for another call.
    func starting(_ session: UUID, warmed: Bool) {
        locked { infos[session] = AgentRunnerInfo(state: .starting, connected: false, warmed: warmed) }
    }

    /// No runner connected: reconnecting, or none at all.
    func detach(_ session: UUID, state: AgentRunnerState = .reconnecting) {
        locked {
            infos[session] = state == .stopped ? nil : AgentRunnerInfo(state: state, connected: false)
        }
    }

    func start(session: UUID) async throws -> AgentRunnerInfo {
        let (error, attach) = locked { () -> (Error?, Bool) in
            _starts.append(session)
            guard let error = _startError else { return (nil, _attachOnStart) }
            if let left = _startErrorCount {
                guard left > 0 else { return (nil, _attachOnStart) }
                _startErrorCount = left - 1
            }
            return (error, _attachOnStart)
        }
        if let error { throw error }
        if attach { self.attach(session) }
        return runnerInfo(session: session)
    }

    /// Every `warm`, in order.
    var warms: [UUID] { locked { _warms } }

    func warm(session: UUID) async -> Bool {
        locked { _warms.append(session) }
        return true
    }

    func send(
        session: UUID, content: [AgentRuntimeContentBlock], attachments: [AgentRuntimeAttachment], commandID: UUID,
        mode: AgentRuntimeSendMode
    ) async throws {
        if let hook = onSend { await hook(session) }
        try lockedThrowing {
            _attempts.append(commandID)
            if let error = _sendError { throw error }
            if _notRunningSends > 0 {
                _notRunningSends -= 1
                infos[session] = nil
                throw AgentRuntimeError.notRunning
            }
            // Like the runner: the answer to a command id is kept, a refusal too.
            if _refusedIDs.contains(commandID) { throw AgentRuntimeError.runnerFailed("the sidecar is stopping") }
            if _sendRefusals > 0 {
                _sendRefusals -= 1
                _refusedIDs.insert(commandID)
                throw AgentRuntimeError.runnerFailed("the sidecar is stopping")
            }
            let text = content.compactMap { block -> String? in
                if case .text(let t) = block { return t }
                return nil
            }.joined()
            // Like the runner: a repeated command id is applied once.
            if !_sent.contains(where: { $0.commandID == commandID }) {
                _sent.append(Sent(session: session, text: text, mode: mode, commandID: commandID, attachments: attachments))
            }
            if _lostAcks > 0 {
                _lostAcks -= 1
                throw AgentRuntimeError.unavailable("The runner didn't answer in time.")
            }
        }
    }

    func respond(session: UUID, requestID: String, response: AgentRuntimeResponse, commandID: String) async throws {
        locked {
            _responded.append(Responded(session: session, requestID: requestID, response: response))
            _respondCommandIDs.append(commandID)
        }
    }

    func interrupt(session: UUID, commandID: String) async throws {
        let hook = locked { () -> (@Sendable (UUID) async -> Void)? in
            _interrupts.append(session)
            _interruptIDs.append(commandID)
            return _onInterrupt
        }
        await hook?(session)
        if let error = interruptError { throw error }
    }

    func forceStop(session: UUID, commandID: String) async throws {
        let error = locked { () -> Error? in
            _forceStops.append(session)
            _interruptIDs.append(commandID)
            return _interruptError
        }
        if let error { throw error }
    }

    func stopTask(session: UUID, taskID: String?, commandID: String) async throws -> [AgentTaskStopOutcome] {
        let (outcomes, error) = locked { () -> ([AgentTaskStopOutcome]?, Error?) in
            _taskStops.append(TaskStop(session: session, taskID: taskID, commandID: commandID))
            return (_taskStopOutcomes, _taskStopError)
        }
        if let error { throw error }
        if let outcomes { return outcomes }
        return taskID.map { [AgentTaskStopOutcome(taskID: $0, stopped: true, status: "stopped")] } ?? []
    }

    @discardableResult
    func setOptions(session: UUID, options: AgentRuntimeOptionsChange, commandID: String) async throws
        -> AgentOptionsReceipt
    {
        let (receipt, hook) = locked {
            _options.append(options)
            return (_optionsReceipt, _onSetOptions)
        }
        await hook?(session, options)
        return receipt
    }

    func catalog(session: UUID) async throws -> AgentRuntimeCatalog {
        let read: AgentRuntimeCatalog? = locked {
            if let catalog = _catalog { _ownCatalog[session] = catalog }
            return _catalog
        }
        guard let read else { throw AgentRuntimeError.notRunning }
        return read
    }

    func cachedCatalog(session: UUID) -> AgentRuntimeCatalog? { locked { _ownCatalog[session] } }

    func latestCatalog(agent: AgentKind) -> AgentRuntimeCatalog? { locked { _latestCatalogs[agent] } }

    func stop(session: UUID, reason: String) async throws {
        let error = locked { () -> Error? in
            _stops.append((session, reason))
            if let error = _stopError { return error }
            infos[session] = nil
            return nil
        }
        if let error { throw error }
    }

    func status(session: UUID) async -> AgentRunnerInfo { runnerInfo(session: session) }

    func runnerInfo(session: UUID) -> AgentRunnerInfo { locked { infos[session] ?? .stopped } }
}

extension FakeAgentRuntime {
    private func lockedThrowing(_ body: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try body()
    }
}

/// #1619's projection, as the router reads it.
final class FakeRequestSource: AgentRuntimeRequestSource, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [UUID: [AgentRuntimeRequest]] = [:]
    private var taskList: [UUID: [AgentRuntimeTask]] = [:]

    func set(_ session: UUID, _ list: [AgentRuntimeRequest]) {
        lock.withLock { requests[session] = list }
    }

    /// The session's tasks, live and ended (crow#1697).
    func setTasks(_ session: UUID, _ list: [AgentRuntimeTask]) {
        lock.withLock { taskList[session] = list }
    }

    func pendingRequests(session: UUID) async throws -> [AgentRuntimeRequest] {
        lock.withLock { requests[session] ?? [] }
    }

    func tasks(session: UUID, includeEnded: Bool) async throws -> [AgentRuntimeTask] {
        lock.withLock { (taskList[session] ?? []).filter { includeEnded || $0.status.isLive } }
    }
}

enum RuntimeFixtures {
    /// A limit the runner reported, resetting in an hour unless told otherwise.
    static func limit(
        since: Date = Date(), resetsAt: Date? = Date().addingTimeInterval(3600)
    ) -> AgentUsageLimit {
        AgentUsageLimit(detectedAt: since, resetsAt: resetsAt, message: "Usage limit reached.", source: .runtime)
    }

    static func approval(
        _ id: String = "request:claude:toolu_bash", kind: AgentRequestKind = .command,
        offered: [AgentRequestDecision]? = [.accept, .acceptForSession, .decline, .cancel],
        capability: AgentRequestResponseCapability = .live(supportsFeedback: true),
        status: AgentRequestStatus = .pending
    ) -> AgentRuntimeRequest {
        AgentRuntimeRequest(
            requestID: id, turnID: "turn:claude:u1", kind: kind, status: status,
            responseCapability: capability, createdAt: "2026-12-08T10:00:00.000Z", toolName: "Bash",
            offeredDecisions: offered)
    }

    static func question(
        _ id: String = "request:claude:toolu_pet",
        capability: AgentRequestResponseCapability = .live(supportsFeedback: false)
    ) -> AgentRuntimeRequest {
        AgentRuntimeRequest(
            requestID: id, turnID: "turn:claude:u1", kind: .userInput, status: .pending,
            responseCapability: capability, createdAt: "2026-12-08T10:00:00.000Z", toolName: "AskUserQuestion",
            questions: [
                AgentRuntimeQuestion(
                    id: "q1", header: "Pet", question: "Which pet?", multiSelect: false,
                    options: [.init(label: "Cat"), .init(label: "Dog")]),
                AgentRuntimeQuestion(
                    id: "q2", header: "Sizes", question: "Which sizes?", multiSelect: true,
                    options: [.init(label: "S"), .init(label: "M"), .init(label: "L")]),
            ])
    }
}
