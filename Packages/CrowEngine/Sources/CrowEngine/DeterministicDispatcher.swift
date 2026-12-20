import CrowCore
import CrowIPC
import Foundation

/// Where a deterministic dispatch came from (crow#1804). Written on its
/// `crowd-automation.log` line, and the dispatch log of #1805 reads it.
public enum DispatchOrigin: String, Sendable, CaseIterable {
    /// The Ticket board's Start Working / Start Exploring, single or batch,
    /// and their `crow` verbs.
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
    /// Embed only trusted comments (`start-work --unattended`). The label
    /// watchers always set it: nobody is at the Manager when a label lands.
    public var unattended: Bool
    public var origin: DispatchOrigin
    /// The notification's body, e.g. `#12: Fix the thing`. Nil: the URL.
    public var label: String?

    public init(url: String, explore: Bool = false, unattended: Bool = false, origin: DispatchOrigin, label: String? = nil) {
        self.url = url
        self.explore = explore
        self.unattended = unattended
        self.origin = origin
        self.label = label
    }
}

/// What a dispatch did: `start-work`'s JSON, as ``StartWorkRunner/run(_:)``
/// returned it.
public struct DispatchOutcome: Equatable, Sendable {
    public var request: DispatchRequest
    public var result: [String: JSONValue]
    /// The created session's name, when the dispatch worked.
    public var sessionName: String?

    public var ok: Bool { result["status"]?.stringValue == "ok" }
    public var sessionID: UUID? { result["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)) }
}

/// How the caller learns a URL was taken. The work itself runs after the
/// answer: `setup.sh` can take longer than any client waits for an RPC.
public enum DispatchAck: String, Equatable, Sendable {
    /// Started in the background.
    case dispatched
    /// The same URL is already being set up; nothing new was started.
    case alreadyDispatching = "already_dispatching"
}

/// Runs URL dispatches through the deterministic `start-work` while the
/// experimental flag is on (crow#1804, epic #1802). Nothing here types into a
/// Manager: the board, Scratch, MCP and label-watcher entry points call
/// ``start(_:)`` in place of `TerminalRouter.send` / `deliverToSDKManager`.
///
/// - At most ``maxConcurrent`` `start-work` runs at once, across every entry
///   point, so a batch runs in parallel but can't start a dozen `setup.sh`s.
/// - A URL already in flight is not started twice (``DispatchAck/alreadyDispatching``).
///   `start-work`'s own path claim covers other spellings of the same ticket.
/// - Each dispatch writes one line to `crowd-automation.log`, and a success
///   sends the Auto-Workspace Created notification naming the new session.
///   A failure is logged only; its fallback Manager and notification are
///   #1806's.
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

        public init(
            run: @escaping @Sendable (StartWorkRequest) async -> [String: JSONValue],
            sessionName: @escaping @Sendable (UUID) async -> String?,
            notify: @escaping @Sendable (String, String, String) async -> Void,
            log: @escaping @Sendable (String) -> Void = { CrowLog.automation($0) }
        ) {
            self.run = run
            self.sessionName = sessionName
            self.notify = notify
            self.log = log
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

    public init(io: IO, maxConcurrent: Int = DeterministicDispatcher.defaultMaxConcurrent) {
        self.io = io
        self.maxConcurrent = max(1, maxConcurrent)
    }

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
        await acquireSlot()
        let result = await io.run(StartWorkRequest(
            url: request.url, explore: request.explore, unattended: request.unattended))
        releaseSlot()
        inFlight.remove(key)

        var outcome = DispatchOutcome(request: request, result: result)
        if outcome.ok, let id = outcome.sessionID {
            outcome.sessionName = await io.sessionName(id) ?? Self.fallbackName(result)
        }
        io.log(Self.logLine(outcome))
        if outcome.ok {
            let name = outcome.sessionName ?? "session"
            await io.notify(
                request.url,
                request.explore ? "Exploration created — \(name)" : "Workspace created — \(name)",
                request.label ?? request.url)
        }
        return outcome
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
    nonisolated static func key(_ url: String) -> String {
        var trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    /// `setup.sh` names the session after its worktree folder.
    nonisolated static func fallbackName(_ result: [String: JSONValue]) -> String? {
        guard let path = result["worktree_path"]?.stringValue, !path.isEmpty else { return nil }
        return (path as NSString).lastPathComponent
    }

    /// The one `crowd-automation.log` line a dispatch writes.
    nonisolated static func logLine(_ outcome: DispatchOutcome) -> String {
        let request = outcome.request
        let mode = request.explore ? " explore" : ""
        let head = "dispatch \(request.origin.rawValue)\(mode) \(request.url):"
        if outcome.ok {
            let id = outcome.sessionID?.uuidString ?? "?"
            let name = outcome.sessionName.map { " (\($0))" } ?? ""
            return "\(head) ok \(id)\(name)"
        }
        let step = outcome.result["step"]?.stringValue ?? "?"
        let message = (outcome.result["message"]?.stringValue ?? "")
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(200)
        return "\(head) error \(step): \(message)"
    }
}
