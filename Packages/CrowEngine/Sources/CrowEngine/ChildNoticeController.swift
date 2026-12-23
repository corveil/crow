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
/// news. A question or an approval stays news while any of its requests is
/// open: a closed request comes out when its event comes in, and again at
/// delivery against the child's event store, so a line never says the child
/// waits on something already answered. A request left answerable only by
/// message is not open (``ChildNotice/isOpen(_:)``): it neither makes news
/// nor keeps a completed run from being news. A run that ended or failed stops
/// being news once the child starts another turn, when that turn's start
/// comes in and again at delivery against its runner, so a line never says
/// the run ended while the child works.
///
/// Each parent has at most one notice waiting: its children's news, one
/// entry per child, kept here until the parent can take it. It goes through
/// ``AgentInputRouter/deliver`` in `queue` mode as
/// ``AgentInputOrigin/childNotice``, once nothing holds the parent:
///
/// - an SDK parent: not stopped since the last message from someone
///   (``AppState/agentStoppedAt``: a Stop sticks), no turn running, no
///   approval or question open (one its runner left answerable by message
///   included, until the next turn, which the answer starts), no usage limit
///   in force, and a runner
///   attached or none at all. A runner that is stopped or parked is started
///   on the same conversation by the delivery itself, since `childNotice`
///   starts a stopped runner. News that comes in while the parent works joins
///   the waiting notice instead of queueing a second one behind its turn.
/// - a terminal parent: as auto-respond types its prompts, once its
///   terminal can take text, its agent hasn't exited to a shell, no
///   permission prompt or question is open, and no usage limit holds it.
///   Crow can't tell a terminal agent's turn from its prompt, so this one
///   doesn't wait for a turn to end; the agent reads the text when it does.
///
/// A child with a line in the last `defaults.childNoticeMinutes` waits for a
/// later notice. An archived or deleted parent gets nothing: its news is
/// dropped and the drop logged. Everything here is in memory: a crowd
/// restart forgets news that hadn't gone yet, and the hold on a parent whose
/// runner went away on a question (as it forgets a Stop), so news after the
/// restart can start that parent's turn.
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
    /// Sessions whose runner went away with a question open, which only a
    /// message can answer now, until their next turn starts: the answer is
    /// that message, and the event store never marks the question answered.
    /// In memory: a crowd restart forgets it.
    private var awaitingAnswer: Set<UUID> = []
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
        // Any session's, as a parent's: its question left for a message answer.
        if let waits = ChildNotice.awaitsAnswer(after: events) {
            if waits { awaitingAnswer.insert(childID) } else { awaitingAnswer.remove(childID) }
        }
        for entry in ChildNotice.events(from: events, requestOpen: requestOpen) {
            note(entry, childID: childID)
        }
        // After the openings: a request opened and closed in one batch is no news.
        let closed = Set(ChildNotice.closedRequests(from: events))
        if !closed.isEmpty { prune(childID: childID) { $0.dropRequests(where: closed.contains) } }
        // After the ends: a run that ended before the batch's last turn started is old news.
        if ChildNotice.leavesTurnRunning(events) { prune(childID: childID) { $0.dropRunEnds() } }
    }

    /// A child's PR merged or closed: the board poll completed it for that.
    public func notePRFinished(childID: UUID, merged: Bool, prNumber: Int?) {
        note(ChildNews.Entry(event: merged ? .prMerged : .prClosed, detail: prNumber.map(String.init)),
             childID: childID)
    }

    /// Take what is no longer news out of a child's waiting news (`change`
    /// returns whether it took anything); a child with nothing left goes
    /// from the notice.
    private func prune(childID: UUID, _ change: (inout ChildNews) -> Bool) {
        for (parentID, list) in waiting {
            guard let index = list.firstIndex(where: { $0.childID == childID }) else { continue }
            var news = list
            guard change(&news[index]) else { continue }
            if news[index].entries.isEmpty { news.remove(at: index) }
            waiting[parentID] = news.isEmpty ? nil : news
        }
    }

    /// Add one event to the child's parent's waiting notice. Returns whether
    /// it did: the trial is on, the child sends notices, its parent exists
    /// and isn't archived, and a request is news the first time only.
    @discardableResult
    func note(_ event: ChildNews.Entry, childID: UUID) -> Bool {
        // The flag last: crowd reads it from config.json, and most sessions
        // aren't children.
        guard let child = session(childID), child.notifiesParent,
              let parentID = child.parentSessionID, isEnabled() else { return false }
        var entry = event
        if !entry.requests.isEmpty {
            var told = toldRequests[childID] ?? []
            entry.requests.removeAll { told.contains($0.id) }
            guard !entry.requests.isEmpty else { return false }
            told += entry.requests.map(\.id)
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
            // The operator stopped it: a notice mustn't start the next turn.
            // Their next message (or another session's, or MCP's) ends that.
            if appState.agentStoppedAt[parentID] != nil {
                return .hold("it was stopped; the notice waits for its next message")
            }
            // Its runner went away on a question: starting it for a notice
            // would run a turn without the answer.
            if awaitingAnswer.contains(parentID) {
                return .hold("its runner went away with a question open; the notice waits for the answer")
            }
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
            let hook = appState.existingHookState(for: parentID)
            if hook?.usageLimit != nil { return .hold("it is at its usage limit") }
            if hook?.pendingNotification != nil { return .hold("it waits on an approval or a question") }
            // Last: reading the pane is a tmux call.
            if let command = router.terminal.paneCommand(managed), AgentReadiness.paneIsShell(command) {
                return .hold("its pane is at a shell")
            }
            return .ready
        }
    }

    /// Send every parent's waiting notice that can go now, the parents side by
    /// side, and return once each has gone or waits. With the trial off, the
    /// waiting news is dropped.
    public func deliverWaiting() async {
        for task in startDeliveries() { await task.value }
    }

    /// Start a delivery for each parent with news waiting and none on its
    /// way, and return without waiting for them: the loop's pass, so a parent
    /// whose runner is slow to start holds up neither the others nor the
    /// next pass. Spawned tasks rather than a task group: a group's child
    /// tasks on the main actor trip the isolation checker.
    @discardableResult
    func startDeliveries() -> [Task<Void, Never>] {
        // Nothing waiting reads nothing, not even the flag (crowd reads it
        // from config.json).
        guard !waiting.isEmpty else { return [] }
        guard isEnabled() else {
            for (parentID, news) in waiting where !news.isEmpty {
                logDrop(parentID, news, why: "the threads.children trial is off")
            }
            waiting = [:]
            return []
        }
        return waiting.keys.filter { sending[$0] == nil }.map { parentID in
            Task { await self.deliver(parentID: parentID) }
        }
    }

    /// Send the parent's waiting notice if it can go now: the children whose
    /// cap allows a line, the others left waiting.
    public func deliver(parentID: UUID) async {
        guard sending[parentID] == nil, let news = waiting[parentID], !news.isEmpty else { return }
        let at = now()
        if let retry = retryAt[parentID], at < retry { return }
        // The cheap checks first: a gone or archived parent, then the cap. A
        // terminal parent's pane is read only when a line could go.
        if case .drop(let why) = Self.lifecycle(session(parentID)) {
            drop(parentID, news, why: why)
            return
        }
        let capped = ChildNotice.ready(news, lastLine: lastLine, interval: interval, now: at)
        guard !capped.isEmpty else { return }
        switch readiness(parentID: parentID) {
        case .drop(let why):
            drop(parentID, news, why: why)
            return
        case .hold(let why):
            noteHeld(parentID, why)
            return
        case .ready:
            heldLogged[parentID] = nil
        }
        let readyIDs = Set(capped.map(\.childID))
        let rest = news.filter { !readyIDs.contains($0.childID) }
        waiting[parentID] = rest.isEmpty ? nil : rest
        sending[parentID] = capped

        // A question or approval answered, or a run ended before the child
        // started another turn, since its event: not news now.
        let ready = await current(capped)
        guard !ready.isEmpty else {
            sending[parentID] = nil
            return
        }
        // Stopped, or otherwise held, while the store was read: wait again.
        if case .hold(let why) = readiness(parentID: parentID) {
            sending[parentID] = nil
            requeue(parentID, ready)
            noteHeld(parentID, why)
            return
        }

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

    /// The children's news as it stands now: without the requests the
    /// child's event store no longer has open (a question or an approval
    /// with none left goes), and without a run that ended or failed if the
    /// child's runner is in a turn again. A child with nothing left is left
    /// out. With no store to ask, or one that can't answer, its requests
    /// stay as they are.
    private func current(_ news: [ChildNews]) async -> [ChildNews] {
        var out: [ChildNews] = []
        for var child in news {
            if router.runnerInfo(child.childID).turnState == "running" { child.dropRunEnds() }
            if let requests = router.requests, child.entries.contains(where: { !$0.requests.isEmpty }),
               let pending = try? await requests.pendingRequests(session: child.childID) {
                let openIDs = Set(pending.filter { ChildNotice.isOpen($0.responseCapability) }.map(\.requestID))
                child.dropRequests { !openIDs.contains($0) }
            }
            if !child.entries.isEmpty { out.append(child) }
        }
        return out
    }

    private func drop(_ parentID: UUID, _ news: [ChildNews], why: String) {
        waiting[parentID] = nil
        forget(parentID)
        logDrop(parentID, news, why: why)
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

    /// Start the waiting deliveries every `interval` seconds until ``stop()``,
    /// without waiting for one to finish. crowd starts it.
    public func start(every interval: TimeInterval = 2) {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.startDeliveries()
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    // MARK: - Following the store

    /// Feed every committed batch that starts or ends a turn, or opens or
    /// closes a request, to `controller`. Runs for crowd's life.
    public nonisolated static func follow(_ store: AgentEventStore, controller: ChildNoticeController) async {
        for await batch in await store.committedBatches() {
            let events = batch.events.map(\.event).filter {
                switch $0.body {
                case .turnStarted, .turnCompleted, .requestOpened, .requestResolved: true
                default: false
                }
            }
            guard !events.isEmpty else { continue }
            let pending = batch.status.pendingRequest
            await controller.noteRuntimeEvents(
                childID: batch.sessionID, events: events,
                requestOpen: pending.map { ChildNotice.isOpen($0.responseCapability) } ?? false)
        }
    }
}
