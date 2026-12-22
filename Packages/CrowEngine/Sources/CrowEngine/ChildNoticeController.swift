import CrowCore
import CrowPersistence
import Foundation

/// Sends each parent its children's news (crow#1831, behind the
/// `threads.children` trial flag). The rules are ``ChildNotice``'s.
///
/// News comes in from two places: a child's committed runtime events (its
/// run ended, a request opened; ``follow(_:controller:)``), and the board
/// poll's completion of a child whose PR merged or closed
/// (``notePRFinished(childID:merged:prNumber:)``). Only a child
/// `spawn-child` started with notices on (``Session/notifiesParent``) has
/// news.
///
/// Each parent has at most one notice waiting: its children's news, one
/// entry per child, kept here until the parent can take it. It goes through
/// ``AgentInputRouter/deliver`` in `queue` mode as
/// ``AgentInputOrigin/childNotice``, once nothing holds the parent:
///
/// - an SDK parent: no turn running, no approval or question open, no usage
///   limit in force, and a runner attached or none at all. A runner that is
///   stopped or parked is started on the same conversation by the delivery
///   itself, since `childNotice` starts a stopped runner. News that comes in
///   while the parent works joins the waiting notice instead of queueing a
///   second one behind its turn.
/// - a terminal parent: as auto-respond types its prompts, once its
///   terminal can take text, its agent hasn't exited to a shell, no
///   permission prompt or question is open, and no usage limit holds it.
///
/// A child with a line in the last `defaults.childNoticeMinutes` waits for a
/// later notice. An archived or deleted parent gets nothing: its news is
/// dropped and the drop logged. Everything here is in memory: a crowd
/// restart forgets news that hadn't gone yet.
@MainActor
public final class ChildNoticeController {
    /// Why a parent's notice goes, waits, or is dropped now.
    public enum Readiness: Equatable, Sendable {
        case ready
        case hold(String)
        case drop(String)
    }

    public let appState: AppState
    public let router: AgentInputRouter
    /// Whether the `threads.children` trial is on, read at each use.
    public var isEnabled: @MainActor () -> Bool
    /// `defaults.childNoticeMinutes`, read at each use.
    public var intervalMinutes: @MainActor () -> Int
    /// Where the `[ChildNotice]` lines go: crowd.log. Tests read them.
    public var log: @MainActor (String) -> Void = { CrowLog.info($0) }
    private let now: @Sendable () -> Date
    private let newCommandID: @Sendable () -> UUID

    /// Each parent's waiting news: one entry per child, oldest first.
    public private(set) var waiting: [UUID: [ChildNews]] = [:]
    /// The news on its way to each parent now.
    public private(set) var sending: [UUID: [ChildNews]] = [:]
    /// When each child's last line went to its parent.
    public private(set) var lastLine: [UUID: Date] = [:]
    /// The requests each child's notices already named, newest last, so a
    /// request the runner sends again doesn't make news twice.
    private var toldRequests: [UUID: [String]] = [:]
    /// The last attempt that didn't go, per parent: the same text goes again
    /// under the same command id, so a runner that took it once applies it
    /// once.
    private var lastAttempt: [UUID: (text: String, commandID: UUID)] = [:]
    /// Failed deliveries in a row per parent, and when the next may run.
    private var failures: [UUID: Int] = [:]
    private var retryAt: [UUID: Date] = [:]
    /// The last "still held" reason logged per parent: logged once, and
    /// again only when it changes.
    private var heldLogged: [UUID: String] = [:]

    /// Failed deliveries before a notice is dropped.
    static let maxFailures = 5
    /// How many request ids are remembered per child.
    static let rememberedRequests = 32

    public init(
        appState: AppState,
        router: AgentInputRouter,
        isEnabled: @escaping @MainActor () -> Bool,
        intervalMinutes: @escaping @MainActor () -> Int = { ConfigDefaults.defaultChildNoticeMinutes },
        now: @escaping @Sendable () -> Date = { Date() },
        newCommandID: @escaping @Sendable () -> UUID = { UUID() }
    ) {
        self.appState = appState
        self.router = router
        self.isEnabled = isEnabled
        self.intervalMinutes = intervalMinutes
        self.now = now
        self.newCommandID = newCommandID
    }

    private func session(_ id: UUID) -> Session? {
        appState.sessions.first(where: { $0.id == id })
    }

    private var interval: TimeInterval {
        let minutes = intervalMinutes()
        let range = ConfigDefaults.childNoticeMinutesRange
        return TimeInterval(range.contains(minutes) ? minutes : ConfigDefaults.defaultChildNoticeMinutes) * 60
    }

    // MARK: - News

    /// A child's committed runtime events. `requestOpen`: a request is still
    /// open after them, so a run that completed says nothing.
    public func noteRuntimeEvents(childID: UUID, events: [AgentRuntimeEvent], requestOpen: Bool) {
        for (entry, requestID) in ChildNotice.events(from: events, requestOpen: requestOpen) {
            note(entry, childID: childID, requestID: requestID)
        }
    }

    /// A child's PR merged or closed: the board poll completed it for that.
    public func notePRFinished(childID: UUID, merged: Bool, prNumber: Int?) {
        note(ChildNews.Entry(event: merged ? .prMerged : .prClosed, detail: prNumber.map(String.init)),
             childID: childID, requestID: nil)
    }

    /// Add one event to the child's parent's waiting notice. Returns whether
    /// it did: the trial is on, the child sends notices, its parent exists
    /// and isn't archived, and a request is news the first time only.
    @discardableResult
    func note(_ entry: ChildNews.Entry, childID: UUID, requestID: String?) -> Bool {
        // The flag last: crowd reads it from config.json, and most sessions
        // aren't children.
        guard let child = session(childID), child.notifiesParent,
              let parentID = child.parentSessionID, isEnabled() else { return false }
        if let requestID {
            var told = toldRequests[childID] ?? []
            guard !told.contains(requestID) else { return false }
            told.append(requestID)
            if told.count > Self.rememberedRequests { told.removeFirst(told.count - Self.rememberedRequests) }
            toldRequests[childID] = told
        }
        let one = ChildNews(childID: childID, childName: child.name, entries: [entry], since: now())
        if case .drop(let why) = Self.lifecycle(session(parentID)) {
            logDrop(parentID, [one], why: why)
            return false
        }
        var list = waiting[parentID] ?? []
        if let index = list.firstIndex(where: { $0.childID == childID }) {
            list[index].add(entry, childName: child.name)
        } else {
            list.append(one)
        }
        waiting[parentID] = list
        return true
    }

    // MARK: - Delivery

    /// Whether the parent is gone or archived, which drops its news.
    static func lifecycle(_ parent: Session?) -> Readiness {
        guard let parent else { return .drop("it no longer exists") }
        if parent.status == .archived { return .drop("it is archived") }
        return .ready
    }

    /// Whether the parent's notice can go now, must wait, or is dropped.
    public func readiness(parentID: UUID) -> Readiness {
        let parent = session(parentID)
        if case .drop(let why) = Self.lifecycle(parent) { return .drop(why) }
        switch router.route(for: parentID) {
        case .unavailable(let why):
            return .hold(why)
        case .runtime:
            let info = router.runnerInfo(parentID)
            // Stopped or parked: the delivery starts it on the same conversation.
            if AgentInputRouter.restartable(info.state) { return .ready }
            guard info.state == .running, info.connected else {
                return .hold("its SDK runner is \(info.state.rawValue), not attached")
            }
            if !info.pendingRequests.isEmpty { return .hold("it waits on an approval or a question") }
            if info.usageLimitInForce(at: now()) != nil { return .hold("it is at its usage limit") }
            if info.turnState == "running" { return .hold("its turn is running") }
            return .ready
        case .terminal(let managed):
            guard router.terminal.canSend(managed) else { return .hold("its terminal can't take text") }
            if appState.agentExitedTerminals[managed.id] != nil { return .hold("its agent isn't running") }
            if let command = router.terminal.paneCommand(managed), AgentReadiness.paneIsShell(command) {
                return .hold("its pane is at a shell")
            }
            let hook = appState.existingHookState(for: parentID)
            if hook?.usageLimit != nil { return .hold("it is at its usage limit") }
            if hook?.pendingNotification != nil { return .hold("it waits on an approval or a question") }
            return .ready
        }
    }

    /// Send every parent's waiting notice that can go now, the parents side by
    /// side, and return once each has gone or waits. With the trial off, the
    /// waiting news is dropped.
    public func deliverWaiting() async {
        // Nothing waiting reads nothing, not even the flag (crowd reads it
        // from config.json).
        guard !waiting.isEmpty else { return }
        guard isEnabled() else {
            for (parentID, news) in waiting where !news.isEmpty {
                logDrop(parentID, news, why: "the threads.children trial is off")
            }
            waiting = [:]
            return
        }
        // Spawned tasks rather than a task group: a group's child tasks on the
        // main actor trip the isolation checker. A parent whose runner is slow
        // to start doesn't hold up the others.
        let tasks = waiting.keys.map { parentID in Task { await self.deliver(parentID: parentID) } }
        for task in tasks { await task.value }
    }

    /// Send the parent's waiting notice if it can go now: the children whose
    /// cap allows a line, the others left waiting.
    public func deliver(parentID: UUID) async {
        guard sending[parentID] == nil, let news = waiting[parentID], !news.isEmpty else { return }
        let at = now()
        if let retry = retryAt[parentID], at < retry { return }
        switch readiness(parentID: parentID) {
        case .drop(let why):
            waiting[parentID] = nil
            forget(parentID)
            logDrop(parentID, news, why: why)
            return
        case .hold(let why):
            noteHeld(parentID, why)
            return
        case .ready:
            heldLogged[parentID] = nil
        }
        let ready = ChildNotice.ready(news, lastLine: lastLine, interval: interval, now: at)
        guard !ready.isEmpty else { return }
        let readyIDs = Set(ready.map(\.childID))
        let rest = news.filter { !readyIDs.contains($0.childID) }
        waiting[parentID] = rest.isEmpty ? nil : rest
        sending[parentID] = ready

        let text = ChildNotice.text(ready)
        let commandID = lastAttempt[parentID].flatMap { $0.text == text ? $0.commandID : nil } ?? newCommandID()
        do {
            try await router.deliver(
                sessionID: parentID, text: text, mode: .queue, origin: .childNotice, commandID: commandID)
        } catch {
            sending[parentID] = nil
            failed(parentID: parentID, news: ready, text: text, commandID: commandID, error: error)
            return
        }
        sending[parentID] = nil
        lastAttempt[parentID] = nil
        failures[parentID] = nil
        retryAt[parentID] = nil
        let sentAt = now()
        for child in ready { lastLine[child.childID] = sentAt }
        log(ChildNotice.logLine(parent: parentID, news: ready))
    }

    /// A delivery that didn't go: the news waits again, ahead of anything
    /// newer from the same children, unless the parent is gone or the
    /// runtime kept refusing it.
    private func failed(parentID: UUID, news: [ChildNews], text: String, commandID: UUID, error: Error) {
        if case AgentInputError.sessionArchived = error {
            logDrop(parentID, news, why: "it is archived")
            forget(parentID)
            return
        }
        if case AgentInputError.sessionNotFound = error {
            logDrop(parentID, news, why: "it no longer exists")
            forget(parentID)
            return
        }
        requeue(parentID, news)
        switch error {
        case AgentInputError.requestPending, AgentInputError.runnerDetached:
            // A hold that came up between the check and the send: it clears
            // on its own, and the same text goes again under the same id.
            lastAttempt[parentID] = (text, commandID)
            noteHeld(parentID, error.localizedDescription)
            return
        default:
            break
        }
        let count = (failures[parentID] ?? 0) + 1
        failures[parentID] = count
        // A refusal wasn't applied, and the runner keeps its answer for the
        // id: the retry needs a new one. Anything else may have arrived.
        if case AgentInputError.runtimeRefused = error {
            lastAttempt[parentID] = nil
        } else {
            lastAttempt[parentID] = (text, commandID)
        }
        if count >= Self.maxFailures {
            let dropped = waiting.removeValue(forKey: parentID) ?? news
            forget(parentID)
            logDrop(parentID, dropped, why: "it refused the notice \(count) times (last: \(error.localizedDescription))")
            return
        }
        retryAt[parentID] = now().addingTimeInterval(TimeInterval(30 * count))
        log("[ChildNotice] not delivered to \(parentID.uuidString) (attempt \(count)): \(error.localizedDescription)")
    }

    /// Put news that didn't go back in front of the parent's waiting news,
    /// merging in what the same children did since.
    private func requeue(_ parentID: UUID, _ news: [ChildNews]) {
        var list = waiting[parentID] ?? []
        for var old in news.reversed() {
            if let index = list.firstIndex(where: { $0.childID == old.childID }) {
                old.merge(list.remove(at: index))
            }
            list.insert(old, at: 0)
        }
        waiting[parentID] = list
    }

    private func forget(_ parentID: UUID) {
        lastAttempt[parentID] = nil
        failures[parentID] = nil
        retryAt[parentID] = nil
        heldLogged[parentID] = nil
    }

    private func noteHeld(_ parentID: UUID, _ why: String) {
        guard heldLogged[parentID] != why else { return }
        heldLogged[parentID] = why
        log("[ChildNotice] holding the notice for \(parentID.uuidString): \(why)")
    }

    /// The drop line: never the `parent=` form, which counts delivered notices.
    private func logDrop(_ parentID: UUID, _ news: [ChildNews], why: String) {
        let children = news.map(\.childID.uuidString).joined(separator: ",")
        let kinds = news.flatMap(\.events).map(\.rawValue)
        var seen: [String] = []
        for kind in kinds where !seen.contains(kind) { seen.append(kind) }
        log("[ChildNotice] dropped the notice for \(parentID.uuidString), \(why): news from \(children) "
            + "(\(seen.joined(separator: ","))) not sent")
    }

    // MARK: - Loop

    private var loop: Task<Void, Never>?

    /// Run ``deliverWaiting()`` every `interval` seconds until ``stop()``.
    /// crowd starts it.
    public func start(every interval: TimeInterval = 2) {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.deliverWaiting()
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    // MARK: - Following the store

    /// Feed every committed batch that ends a turn or opens a request to
    /// `controller`. Runs for crowd's life.
    public nonisolated static func follow(_ store: AgentEventStore, controller: ChildNoticeController) async {
        for await batch in await store.committedBatches() {
            let events = batch.events.map(\.event).filter {
                switch $0.body {
                case .turnCompleted, .requestOpened: true
                default: false
                }
            }
            guard !events.isEmpty else { continue }
            await controller.noteRuntimeEvents(
                childID: batch.sessionID, events: events, requestOpen: batch.status.pendingRequest != nil)
        }
    }
}
