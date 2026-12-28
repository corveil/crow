import CrowCore
import CrowIPC
import Foundation

/// Where a deterministic dispatch came from (crow#1804). Written on its
/// `crowd-automation.log` line and its ``DispatchLogEntry`` (#1805).
public enum DispatchOrigin: String, Sendable, CaseIterable {
    /// The New box, the Ticket board's Start Working / Start Exploring, single
    /// or batch, and their `crow` verbs.
    case board
    /// Scratch **Work**.
    case scratch
    /// MCP `start_work`.
    case mcp
    /// The `crow:auto` label watcher.
    case auto = "crow:auto"
    /// The `crow:explore` label watcher.
    case explore = "crow:explore"
}

/// One URL to dispatch.
public struct DispatchRequest: Equatable, Sendable {
    public var url: String
    public var explore: Bool
    /// Set to start the epic's cascade session (``StartWorkRequest/cascade``).
    public var cascade: EpicCascade?
    /// Embed only trusted comments (`start-work --unattended`). The label
    /// watchers always set it: nobody is at the Manager when a label lands.
    public var unattended: Bool
    public var origin: DispatchOrigin
    /// The notification's body, e.g. `#12: Fix the thing`. Nil: the URL.
    public var label: String?
    /// The only workspace `start-work` may set the ticket up in
    /// (``StartWorkRequest/workspace``). Nil: wherever it places it.
    public var workspace: String?
    /// The agent, model, effort and permission mode picked in New
    /// (crow#1988). Empty: the configured defaults.
    public var choice: AgentStartChoice

    public init(
        url: String, explore: Bool = false, cascade: EpicCascade? = nil, unattended: Bool = false, origin: DispatchOrigin, label: String? = nil,
        workspace: String? = nil, choice: AgentStartChoice = AgentStartChoice()
    ) {
        self.url = url
        self.explore = explore
        self.cascade = cascade
        self.unattended = unattended
        self.origin = origin
        self.label = label
        self.workspace = workspace
        self.choice = choice
    }
}

/// What a dispatch did: `start-work`'s JSON, as ``StartWorkRunner/run(_:)``
/// returned it.
public struct DispatchOutcome: Equatable, Sendable {
    public var request: DispatchRequest
    public var result: [String: JSONValue]
    /// The created session's name, when the dispatch worked.
    public var sessionName: String?
    /// The Manager a failure was handed to (crow#1806).
    public var fallbackManager: DispatchFallbackManager?
    /// Why a failure was handed to no Manager.
    public var noFallbackReason: String?

    public var ok: Bool { result["status"]?.stringValue == "ok" }
    public var sessionID: UUID? { result["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)) }
}

/// How a caller of ``DeterministicDispatcher/start(_:)`` learns a URL was
/// taken. The work itself runs after the answer: `setup.sh` can take longer than any client waits for an RPC.
public enum DispatchAck: String, Equatable, Sendable {
    /// Started in the background.
    case dispatched
    /// The same URL is already being set up; nothing new was started.
    case alreadyDispatching = "already_dispatching"
}

/// Runs every ticket link through the deterministic `start-work` (crow#1804,
/// epic #1802; the only path since crow#1988). Nothing here types into a
/// Manager. The board, Scratch, MCP and label-watcher entry points call
/// ``start(_:)``; New calls ``dispatch(_:)``, which waits for the outcome.
///
/// - At most ``maxConcurrent`` `start-work` runs at once, across every entry
///   point, so a batch runs in parallel but can't start a dozen `setup.sh`s.
/// - A URL already in flight is not started twice (``DispatchAck/alreadyDispatching``).
///   `start-work`'s own path claim covers other spellings of the same ticket.
/// - Each dispatch writes one line to `crowd-automation.log` and one entry to
///   the dispatch log (crow#1805), and a success
///   sends the Auto-Workspace Created notification naming the new session.
/// - A failure (anything `start-work` didn't retry its way past) opens a
///   fresh extra Manager tagged with the ticket's workspace to finish the
///   setup (crow#1806, ``DispatchFallback``), linked from the log line and the
///   notification. With no workspace to tag it with, no session is created:
///   the failure goes on the ticket's board row (``failureNotes``) and in a
///   notification. The primary Manager is never the fallback.
public actor DeterministicDispatcher {
    public struct IO: Sendable {
        /// `start-work`, with the config read fresh.
        public var run: @Sendable (StartWorkRequest) async -> [String: JSONValue]
        /// A session's name, once `setup.sh` has created it.
        public var sessionName: @Sendable (UUID) async -> String?
        /// Push an `autoWorkspaceCreated` notification.
        public var notify: @Sendable (_ key: String, _ title: String, _ body: String) async -> Void
        /// One `crowd-automation.log` line.
        public var log: @Sendable (String) -> Void
        /// The config, read fresh, for a failure's fallback workspace.
        public var config: @Sendable () -> AppConfig?
        /// Open an extra Manager tagged with `workspaceID`, with `prompt` as
        /// its first message, under `name` made unique. Nil when none could be.
        public var createManager: @Sendable (_ name: String, _ prompt: String, _ workspaceID: UUID) async -> DispatchFallbackManager?
        /// Add the finished dispatch to the dispatch log
        /// (crow#1805). Production writes a
        /// ``DispatchLog``; the default keeps nothing.
        public var record: @Sendable (DispatchOutcome) -> Void

        public init(
            run: @escaping @Sendable (StartWorkRequest) async -> [String: JSONValue],
            sessionName: @escaping @Sendable (UUID) async -> String?,
            notify: @escaping @Sendable (String, String, String) async -> Void,
            config: @escaping @Sendable () -> AppConfig? = { nil },
            createManager: @escaping @Sendable (String, String, UUID) async -> DispatchFallbackManager? = { _, _, _ in nil },
            log: @escaping @Sendable (String) -> Void = { CrowLog.automation($0) },
            record: @escaping @Sendable (DispatchOutcome) -> Void = { _ in }
        ) {
            self.run = run
            self.sessionName = sessionName
            self.notify = notify
            self.config = config
            self.createManager = createManager
            self.log = log
            self.record = record
        }
    }

    /// `start-work` runs allowed at once. Each one is a `setup.sh` with a
    /// worktree add and an agent launch.
    public static let defaultMaxConcurrent = 3

    public let maxConcurrent: Int
    private let io: IO
    private var running = 0
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []
    private var inFlight: Set<String> = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var failures: [String: DispatchFailureNote] = [:]
    private let now: @Sendable () -> Date

    public init(
        io: IO, maxConcurrent: Int = DeterministicDispatcher.defaultMaxConcurrent,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.io = io
        self.maxConcurrent = max(1, maxConcurrent)
        self.now = now
    }

    /// The last failure of each URL whose latest dispatch failed, keyed like
    /// the in-flight set (``key(_:)``). The Ticket board's rows read it.
    public func failureNotes() -> [String: DispatchFailureNote] { failures }

    /// The failure note for `url`, if its latest dispatch failed.
    public func failureNote(for url: String) -> DispatchFailureNote? { failures[Self.key(url)] }

    /// Start each request in the background and answer at once, one ack per
    /// request, in order. A URL repeated within `requests` is started once.
    @discardableResult
    public func start(_ requests: [DispatchRequest]) -> [DispatchAck] {
        requests.map { request in
            let key = Self.key(request.url)
            guard inFlight.insert(key).inserted else {
                io.log("dispatch \(request.origin.rawValue) \(request.url): already being set up; not started again")
                return .alreadyDispatching
            }
            let id = UUID()
            tasks[id] = Task {
                _ = await self.runClaimed(request, key: key)
                self.finished(id)
            }
            return .dispatched
        }
    }

    /// Run one request to the end and return what it did. The background
    /// path of ``start(_:)`` runs the same steps. Nil when the URL is already
    /// in flight.
    public func dispatch(_ request: DispatchRequest) async -> DispatchOutcome? {
        let key = Self.key(request.url)
        guard inFlight.insert(key).inserted else {
            io.log("dispatch \(request.origin.rawValue) \(request.url): already being set up; not started again")
            return nil
        }
        return await runClaimed(request, key: key)
    }

    /// Wait until every started dispatch has finished. For tests, here and
    /// in CrowDaemon's.
    public func waitUntilIdle() async {
        while let task = tasks.values.first {
            await task.value
        }
    }

    /// URLs being set up right now. Tests only.
    var inFlightURLs: Set<String> { inFlight }

    // MARK: -

    private func runClaimed(_ request: DispatchRequest, key: String) async -> DispatchOutcome {
        // A new try replaces the row's old failure, whatever it ends in.
        failures[key] = nil
        await acquireSlot()
        // A start that waits for another to clone its repo gives its slot up.
        let slot = StartWorkSlot(release: { await self.releaseSlot() }, acquire: { await self.acquireSlot() })
        let result = await StartWorkSlot.$current.withValue(slot) {
            await io.run(StartWorkRequest(
                url: request.url, explore: request.explore, cascade: request.cascade, unattended: request.unattended,
                workspace: request.workspace, choice: request.choice))
        }
        releaseSlot()
        // The URL stays claimed until its outcome is recorded: a failure's
        // fallback Manager (or the reason there is none) and its board note
        // exist before a second Start Working can run, so a retry during
        // `handOff` answers `already_dispatching` instead of racing the
        // Manager that is finishing `partial.session_id` (crow#1806 review).
        defer { inFlight.remove(key) }

        var outcome = DispatchOutcome(request: request, result: result)
        if outcome.ok, let id = outcome.sessionID {
            outcome.sessionName = await io.sessionName(id) ?? Self.fallbackName(result)
        }
        if outcome.ok {
            io.log(Self.logLine(outcome))
            io.record(outcome)
            let name = outcome.sessionName ?? "session"
            let warning = StartWorkRunner.warningText(result).map { ". Warning: \(DispatchFallback.oneLine($0, limit: 300))" }
            await io.notify(
                request.url,
                "\(Self.noun(request)) created — \(name)",
                (request.label ?? request.url) + (warning ?? ""))
            return outcome
        }
        await handOff(&outcome)
        io.log(Self.logLine(outcome))
        // Recorded once the fallback Manager (or why there is none) is known,
        // so the log can link it (crow#1805).
        io.record(outcome)
        let step = result["step"]?.stringValue ?? "?"
        let message = result["message"]?.stringValue ?? ""
        failures[key] = DispatchFailureNote(
            url: request.url, step: step, message: message, fallbackManager: outcome.fallbackManager,
            noFallbackReason: outcome.noFallbackReason, at: now())
        let (title, body) = Self.failureNotification(outcome)
        await io.notify(outcome.fallbackManager?.id.uuidString ?? request.url, title, body)
        return outcome
    }

    /// Open the fallback Manager for a failure, or record why there is none
    /// (crow#1806).
    private func handOff(_ outcome: inout DispatchOutcome) async {
        let step = outcome.result["step"]?.stringValue ?? "?"
        if let reason = DispatchFallback.skipReason(step: step) {
            outcome.noFallbackReason = reason
            return
        }
        guard let config = io.config() else {
            outcome.noFallbackReason = "Crow's config could not be read"
            return
        }
        guard let workspace = DispatchFallback.workspace(
            result: outcome.result, url: outcome.request.url, config: config) else {
            outcome.noFallbackReason = DispatchFallback.noWorkspaceReason
            return
        }
        let manager = await io.createManager(
            DispatchFallback.managerName(url: outcome.request.url, config: config),
            DispatchFallback.brief(request: outcome.request, result: outcome.result),
            workspace.id)
        if let manager {
            outcome.fallbackManager = manager
        } else {
            outcome.noFallbackReason = "the Manager for workspace \(workspace.name) could not be created"
        }
    }

    private func finished(_ id: UUID) {
        tasks[id] = nil
    }

    private func acquireSlot() async {
        if running < maxConcurrent {
            running += 1
            return
        }
        // `releaseSlot` hands its slot straight to the first waiter, so
        // `running` stays counted across the hand-off.
        await withCheckedContinuation { slotWaiters.append($0) }
    }

    private func releaseSlot() {
        if slotWaiters.isEmpty {
            running -= 1
        } else {
            slotWaiters.removeFirst().resume()
        }
    }

    // MARK: Pure helpers

    /// The in-flight key: the URL without surrounding whitespace or a
    /// trailing slash.
    public nonisolated static func key(_ url: String) -> String {
        var trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    /// `setup.sh` names the session after its worktree folder.
    nonisolated static func fallbackName(_ result: [String: JSONValue]) -> String? {
        guard let path = result["worktree_path"]?.stringValue, !path.isEmpty else { return nil }
        return (path as NSString).lastPathComponent
    }

    /// What a dispatch makes, as its notifications call it.
    nonisolated static func noun(_ request: DispatchRequest) -> String {
        request.explore ? "Exploration" : request.cascade != nil ? "Cascade" : "Workspace"
    }

    /// The one `crowd-automation.log` line a dispatch writes.
    nonisolated static func logLine(_ outcome: DispatchOutcome) -> String {
        let request = outcome.request
        let mode = request.explore ? " explore" : request.cascade != nil ? " cascade" : ""
        let head = "dispatch \(request.origin.rawValue)\(mode) \(request.url):"
        let cloned = StartWorkRunner.clonedText(outcome.result)
        if outcome.ok {
            let id = outcome.sessionID?.uuidString ?? "?"
            let name = outcome.sessionName.map { " (\($0))" } ?? ""
            let warning = StartWorkRunner.warningText(outcome.result).map { " warning: \($0)" } ?? ""
            return "\(head) ok \(id)\(name)\(cloned)\(warning)"
        }
        let step = outcome.result["step"]?.stringValue ?? "?"
        let message = (outcome.result["message"]?.stringValue ?? "")
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(200)
        var line = "\(head) error \(step): \(message)\(cloned)"
        if let manager = outcome.fallbackManager {
            line += " → fallback Manager \(manager.id.uuidString) (\(manager.name))"
        } else if let reason = outcome.noFallbackReason {
            line += " → no fallback Manager: \(reason)"
        }
        return line
    }

    /// A failed dispatch's notification title and body. Its key is the
    /// fallback Manager's id when there is one, so a click opens that Manager.
    nonisolated static func failureNotification(_ outcome: DispatchOutcome) -> (title: String, body: String) {
        let request = outcome.request
        let what = noun(request)
        let step = outcome.result["step"]?.stringValue ?? "?"
        let message = DispatchFallback.oneLine(outcome.result["message"]?.stringValue ?? "", limit: 160)
        let subject = request.label ?? request.url
        if let manager = outcome.fallbackManager {
            return ("\(what) setup failed — handed to \(manager.name)", "\(subject): \(step): \(message)")
        }
        let reason = outcome.noFallbackReason.map { " No session was created: \($0)." } ?? ""
        return ("\(what) setup failed", "\(subject): \(step): \(message)\(reason)")
    }
}
