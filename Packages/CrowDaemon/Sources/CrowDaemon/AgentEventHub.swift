import CrowCore
import CrowIPC
import CrowPersistence
import Foundation

/// A frame for one `/rpc` connection's single writer. `written` runs once the
/// writer has put it on the socket.
struct RPCOutboundFrame: Sendable {
    var text: String
    /// Off for a reply that carries a credential (`WebSocketDeflate`).
    var compress: Bool
    var written: (@Sendable () -> Void)?

    init(text: String, compress: Bool = true, written: (@Sendable () -> Void)? = nil) {
        self.text = text
        self.compress = compress
        self.written = written
    }
}

/// Pushes each SDK session's committed events to the `/rpc` connections that
/// follow it (crow#1620).
///
/// A browser subscribes to one session at a time over its `/rpc` WebSocket
/// (`agent-events-subscribe`), from the last `session_seq` it has. Only
/// connections subscribed to a session get its events; `EventHub.broadcast`
/// carries none of them.
///
/// **Subscribe without a gap.** The subscription is registered first and
/// buffers whatever is published meanwhile. Then the store's high-water mark
/// `H` and pruned-through mark `P` are read with the events after the cursor,
/// in one transaction. The answer (a replay up to `H`, or a snapshot) goes out
/// on the connection's writer, then the buffered events above `H`, and from
/// then on each live event. An event committed during the subscribe is sent
/// once: in the replay when it is at or below `H`, live when above.
///
/// **A snapshot instead of a replay** when the cursor is absent, above `H` or
/// below `P`, or the replay would be more than `replayEvents` events or
/// `replayBytes` encoded. A snapshot holds the status row, the open requests
/// and the main conversation's newest items, fits in one frame, and pages
/// older items, and each subagent's thread, through `get-agent-snapshot`.
/// A browser that holds nothing of the session asks for a small first page
/// (`max_bytes`), so a slow link shows the newest messages in a second or two
/// instead of after a whole frame; it pages back at once to fill its screen.
/// Only that browser may ask: one that holds items needs the full page, since
/// an item it holds that changed while it was away, and sits below the page,
/// would stay as it was. So `max_bytes` is ignored beside a cursor. What is
/// still at work above the page comes beside it (`open_items`), and what had
/// no room there is named (`open_items_left_out`).
/// A subagent's items never count against the main conversation's page
/// (crow#1732); each open request's call, and the calls above it, come
/// beside the page wherever they sit, so a subagent's approval shows its
/// command and its subagent.
///
/// **Live frames.** Each event goes out as an `agent-event` frame. Within
/// `coalesceWindow`, consecutive snapshots of one running item collapse into
/// the newest, which keeps its own `session_seq`; any other event flushes the
/// waiting ones first, so the order holds. When a running item's text only
/// grew since the snapshot last sent to that subscriber, an `agent-text-delta`
/// frame carries the new text alone. Every frame names the `session_seq` of
/// the frame before it on that subscription (`prev_session_seq`), so a client
/// can tell a gap from a coalesced update.
///
/// **Budget.** A subscriber's unwritten frames are capped at `queueFrames` or
/// `queueBytes`. Past that, or for an event whose frame would exceed
/// `frameBytes`, the subscription is dropped with an `agent-events-reset`
/// frame, and the client subscribes again from its cursor.
///
/// **No silent gap.** Every writer hands the hub what it stored: the runner
/// sink on its serial lane, and restart recovery after its own appends. An
/// event more than one past the last one queued for a subscriber means the
/// hub missed some (another writer's batch is still on its way); the
/// subscriber gets a `gap` reset and replays from its cursor, and the late
/// batch is then dropped as already sent.
actor AgentEventHub {
    struct Limits: Sendable, Equatable {
        var replayEvents = 128
        var replayBytes = 1 << 20
        /// No push frame, and no subscribe answer, is larger than this.
        var frameBytes = 1 << 20
        var queueFrames = 1_000
        var queueBytes = 8 << 20
        var coalesceWindow: Duration = .milliseconds(50)
        var pendingUpdates = 512
        /// The main conversation's newest items a snapshot holds at most.
        var snapshotItems = 200
        /// Room beside a snapshot's page for what is still at work above it.
        var openItemBytes = 64 << 10
    }

    typealias Send = @Sendable (RPCOutboundFrame) -> Void
    typealias Sleep = @Sendable (Duration) async throws -> Void
    /// Throws when the session's events may not be read.
    typealias Authorize = @Sendable (UUID) async throws -> Void

    static let subscribeMethod = "agent-events-subscribe"
    static let unsubscribeMethod = "agent-events-unsubscribe"
    static let eventMethod = "agent-event"
    static let deltaMethod = "agent-text-delta"
    static let resetMethod = "agent-events-reset"

    /// Why a reset was sent.
    enum ResetReason: String, Sendable {
        /// The subscriber's unwritten frames passed the budget: subscribe
        /// again from the cursor.
        case backlog
        /// One event was too large for a frame: subscribe again without a
        /// cursor and take a snapshot.
        case tooLarge = "too_large"
        /// The hub was handed an event past one it never got: subscribe
        /// again from the cursor, and the replay fills the gap.
        case gap
    }

    /// The error a transport without a push channel answers the two
    /// WebSocket-only methods with.
    static func needsWebSocket(_ method: String) -> String {
        "\(method) binds a push stream to one /rpc WebSocket connection, so it works only there. "
            + "Read a session's events with get-agent-events (crow agent-events) instead."
    }

    private let store: AgentEventStore?
    private let limits: Limits
    private let sleep: Sleep
    private let authorize: Authorize
    private let log: @Sendable (String) -> Void
    /// Test hook: runs once a subscription is registered, before the marks
    /// are read, so a test can commit events in that window.
    private let afterRegistering: (@Sendable (UUID) async -> Void)?
    /// session → connection → subscription.
    private var subscriptions: [UUID: [UUID: Subscription]] = [:]
    /// Subscribes still opening, per connection.
    private var opening: [UUID: Int] = [:]
    /// Connections that closed while a subscribe of theirs was opening. Such
    /// a subscribe registers nothing; the entry goes with the last of them.
    private var closedWhileOpening: Set<UUID> = []
    private let encoder = JSONEncoder()

    init(
        store: AgentEventStore?,
        limits: Limits = Limits(),
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        authorize: @escaping Authorize = { _ in },
        log: @escaping @Sendable (String) -> Void = { _ in },
        afterRegistering: (@Sendable (UUID) async -> Void)? = nil
    ) {
        self.store = store
        self.limits = limits
        self.sleep = sleep
        self.authorize = authorize
        self.log = log
        self.afterRegistering = afterRegistering
    }

    // MARK: - Requests

    /// Answers `agent-events-subscribe` or `agent-events-unsubscribe` from
    /// `connection`, writing the response and any live frames through `send`.
    func handle(_ request: JSONRPCRequest, connection: UUID, send: @escaping Send) async {
        let params = request.params ?? [:]
        guard let raw = params["session_id"]?.stringValue, let session = UUID(uuidString: raw) else {
            respond(send, .error(id: request.id, code: RPCErrorCode.invalidParams, message: "session_id must be a session UUID"))
            return
        }
        switch request.method {
        case Self.subscribeMethod:
            var after: Int64?
            switch params["after_session_seq"] {
            case nil, .null?: after = nil
            case .int(let value)? where value >= 0: after = Int64(value)
            default:
                respond(send, .error(
                    id: request.id, code: RPCErrorCode.invalidParams,
                    message: "after_session_seq must be a session_seq (0 or more)"))
                return
            }
            let maxBytes: Int?
            do {
                maxBytes = try AgentEventsRPC.maxBytes(params)
            } catch {
                respond(send, .error(id: request.id, code: Self.code(error), message: error.localizedDescription))
                return
            }
            await subscribe(
                id: request.id, connection: connection, session: session, after: after,
                firstPageBytes: after == nil ? maxBytes : nil, send: send)
        case Self.unsubscribeMethod:
            unsubscribe(connection: connection, session: session)
            respond(send, .success(id: request.id, result: ["ok": .bool(true), "session_id": .string(raw)]))
        default:
            respond(send, .error(id: request.id, code: RPCErrorCode.methodNotFound, message: "Unknown method \(request.method)"))
        }
    }

    private func subscribe(
        id: Int, connection: UUID, session: UUID, after: Int64?, firstPageBytes: Int?, send: @escaping Send
    ) async {
        opening[connection, default: 0] += 1
        defer { openingEnded(connection) }
        // A refusal here is permanent: the session doesn't exist or never ran
        // on the SDK runtime. It says so, and the browser shows it instead of
        // trying again (crow#1677).
        do {
            try await authorize(session)
        } catch {
            respond(send, .error(
                id: id, code: Self.code(error), message: error.localizedDescription, data: Self.noRetry))
            return
        }
        guard let store else {
            respond(send, .error(
                id: id, code: RPCErrorCode.applicationError, message: AgentEventsRPC.storeClosed, data: Self.noRetry))
            return
        }
        // The socket closed while this was authorizing: `unsubscribeAll` has
        // already run, so a subscription registered now would never be dropped.
        guard !closedWhileOpening.contains(connection) else {
            respond(send, .error(id: id, code: RPCErrorCode.applicationError, message: Self.connectionClosed))
            return
        }
        // 1. Registered, buffering, before the marks are read.
        let subscription = Subscription(connection: connection, session: session, send: send)
        subscriptions[session, default: [:]][connection]?.close()
        subscriptions[session, default: [:]][connection] = subscription
        await afterRegistering?(session)

        // 2–3. The marks, and a replay or a snapshot.
        let start: (result: [String: JSONValue], highWater: Int64)
        do {
            start = try await opening(store: store, session: session, after: after, firstPageBytes: firstPageBytes)
        } catch {
            if isCurrent(subscription) { remove(subscription) }
            respond(send, .error(id: id, code: RPCErrorCode.applicationError, message: "Can't read the session's events: \(error)"))
            return
        }
        // 4. The answer, on the connection's single writer.
        respond(send, .success(id: id, result: start.result))
        // An unsubscribe or a newer subscribe came first: it owns the stream.
        guard isCurrent(subscription) else { return }
        // 5–6. What was published meanwhile above `H`, then live.
        subscription.sentSeq = start.highWater
        subscription.queuedSeq = start.highWater
        subscription.live = true
        let buffered = subscription.buffered
        subscription.buffered = []
        deliver(buffered, to: subscription)
    }

    /// Drops one subscription of `connection`.
    func unsubscribe(connection: UUID, session: UUID) {
        guard let subscription = subscriptions[session]?[connection] else { return }
        remove(subscription)
    }

    /// Drops every subscription of `connection`: its socket closed. A
    /// subscribe of it still opening registers nothing.
    func unsubscribeAll(connection: UUID) {
        if opening[connection] != nil { closedWhileOpening.insert(connection) }
        for session in Array(subscriptions.keys) {
            if let subscription = subscriptions[session]?[connection] { remove(subscription) }
        }
    }

    private func openingEnded(_ connection: UUID) {
        let left = (opening[connection] ?? 1) - 1
        if left > 0 {
            opening[connection] = left
        } else {
            opening[connection] = nil
            closedWhileOpening.remove(connection)
        }
    }

    static let connectionClosed = "The connection closed before the subscription opened."

    /// A subscribe error's `data` when trying again won't help.
    static let noRetry: JSONValue = .object(["retry": .bool(false)])

    /// How many connections follow `session`, for tests and diagnostics.
    func subscriberCount(session: UUID) -> Int {
        subscriptions[session]?.count ?? 0
    }

    /// Connections with a subscribe still opening, or closed during one: both
    /// go back to empty once those subscribes end. For tests.
    var openingConnectionCount: Int { opening.count + closedWhileOpening.count }

    // MARK: - Publish

    /// Committed events of `session`, in `session_seq` order. Called once per
    /// commit, in commit order, after the runner was acked.
    func publish(session: UUID, events: [AgentStoredEvent]) {
        guard let followers = subscriptions[session], !events.isEmpty else { return }
        let ordered = events.map(\.event).sorted { ($0.sessionSeq ?? 0) < ($1.sessionSeq ?? 0) }
        for subscription in followers.values {
            if subscription.live {
                deliver(ordered, to: subscription)
            } else {
                subscription.buffered.append(contentsOf: ordered)
            }
        }
    }

    private func deliver(_ events: [AgentRuntimeEvent], to subscription: Subscription) {
        for event in events {
            guard !subscription.closed else { return }
            let seq = event.sessionSeq ?? 0
            guard seq > subscription.queuedSeq else { continue }
            guard seq == subscription.queuedSeq + 1 else {
                flushPending(subscription)
                if !subscription.closed { reset(subscription, .gap) }
                return
            }
            subscription.queuedSeq = seq
            if case .itemUpserted(let item) = event.body, item.status == .running {
                if let last = subscription.pending.last, case .itemUpserted(let waiting) = last.body,
                   waiting.itemID == item.itemID {
                    subscription.pending[subscription.pending.count - 1] = event
                } else {
                    subscription.pending.append(event)
                }
                if subscription.pending.count >= limits.pendingUpdates {
                    flushPending(subscription)
                } else {
                    armWindow(subscription)
                }
            } else {
                flushPending(subscription)
                send(event, to: subscription)
            }
        }
    }

    private func armWindow(_ subscription: Subscription) {
        guard subscription.window == nil else { return }
        subscription.windowGeneration += 1
        let generation = subscription.windowGeneration
        let sleep = self.sleep
        let window = limits.coalesceWindow
        let (session, connection, token) = (subscription.session, subscription.connection, subscription.token)
        subscription.window = Task { [weak self] in
            do { try await sleep(window) } catch { return }
            await self?.windowEnded(session: session, connection: connection, token: token, generation: generation)
        }
    }

    private func windowEnded(session: UUID, connection: UUID, token: UUID, generation: Int) {
        guard let subscription = subscriptions[session]?[connection], subscription.token == token,
              subscription.windowGeneration == generation else { return }
        subscription.window = nil
        flushPending(subscription)
    }

    private func flushPending(_ subscription: Subscription) {
        subscription.window?.cancel()
        subscription.window = nil
        subscription.windowGeneration += 1
        let waiting = subscription.pending
        subscription.pending = []
        for event in waiting {
            guard !subscription.closed else { return }
            send(event, to: subscription)
        }
    }

    // MARK: - Frames

    private func send(_ event: AgentRuntimeEvent, to subscription: Subscription) {
        let seq = event.sessionSeq ?? 0
        let text: String
        switch event.body {
        case .itemUpserted(let item):
            if let delta = Self.textDelta(from: subscription.items[item.itemID], to: item) {
                text = encode(DeltaFrame(params: .init(
                    session_id: subscription.session.uuidString, session_seq: seq,
                    prev_session_seq: subscription.sentSeq, item_id: item.itemID,
                    offset: delta.offset, text: delta.text)))
            } else {
                text = eventFrame(event, subscription)
            }
            // Only running items can take a delta; the rest aren't kept.
            subscription.items[item.itemID] = item.status == .running ? item : nil
        case .itemDelta(let delta):
            if var known = subscription.items[delta.itemID] {
                known.text = (known.text ?? "") + delta.text
                subscription.items[delta.itemID] = known
            }
            text = eventFrame(event, subscription)
        default:
            text = eventFrame(event, subscription)
        }
        let size = text.utf8.count
        if size > limits.frameBytes {
            reset(subscription, .tooLarge)
            return
        }
        let backlog = subscription.backlog.current
        if backlog.frames + 1 > limits.queueFrames || backlog.bytes + size > limits.queueBytes {
            reset(subscription, .backlog)
            return
        }
        subscription.backlog.add(size)
        let counter = subscription.backlog
        subscription.send(RPCOutboundFrame(text: text, written: { counter.remove(size) }))
        subscription.sentSeq = seq
    }

    private func eventFrame(_ event: AgentRuntimeEvent, _ subscription: Subscription) -> String {
        encode(EventFrame(params: .init(
            session_id: subscription.session.uuidString, session_seq: event.sessionSeq ?? 0,
            prev_session_seq: subscription.sentSeq, event: event)))
    }

    private func reset(_ subscription: Subscription, _ reason: ResetReason) {
        remove(subscription)
        log("agent events: \(subscription.session.uuidString): reset a subscriber (\(reason.rawValue))")
        subscription.send(RPCOutboundFrame(text: encode(ResetFrame(params: .init(
            session_id: subscription.session.uuidString, reason: reason.rawValue)))))
    }

    /// The new text, when `item` differs from the last snapshot sent only by
    /// text that extends it. Offsets count UTF-16 code units, as a browser's
    /// string length does; the split falls on a scalar boundary.
    static func textDelta(from previous: AgentRuntimeItem?, to item: AgentRuntimeItem) -> (offset: Int, text: String)? {
        guard let previous, let new = item.text else { return nil }
        let old = previous.text ?? ""
        var same = item
        same.text = previous.text
        guard same == previous else { return nil }
        let oldScalars = old.unicodeScalars
        let newScalars = new.unicodeScalars
        guard newScalars.count > oldScalars.count, newScalars.starts(with: oldScalars) else { return nil }
        let suffix = String(String.UnicodeScalarView(newScalars.dropFirst(oldScalars.count)))
        return (old.utf16.count, suffix)
    }

    private func encode<T: Encodable>(_ frame: T) -> String {
        guard let data = try? encoder.encode(frame) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private func respond(_ send: Send, _ response: JSONRPCResponse) {
        send(RPCOutboundFrame(text: encode(response)))
    }

    private static func code(_ error: Error) -> Int {
        (error as? RPCErrorCoded)?.rpcErrorCode ?? RPCErrorCode.applicationError
    }

    // MARK: - Opening

    /// A replay after `after` up to the high-water mark, or a snapshot, with
    /// that mark. `firstPageBytes` is how much of items the snapshot's page
    /// holds for a reader with nothing of the session; nil fills the frame.
    private func opening(
        store: AgentEventStore, session: UUID, after: Int64?, firstPageBytes: Int?
    ) async throws -> (result: [String: JSONValue], highWater: Int64) {
        if let after {
            let page = try await store.events(
                session: session, after: after, limit: limits.replayEvents, maxBytes: limits.replayBytes)
            if !page.snapshotRequired, !page.hasMore, after <= page.highWater {
                var result = AgentEventsRPC.pageJSON(session: session, page: page)
                result["mode"] = .string("replay")
                if encodedSize(result) <= limits.frameBytes { return (result, page.highWater) }
            }
        }
        // The main conversation's page: a subagent's thread pages on its own.
        let snapshot = try await store.snapshot(
            session: session, thread: AgentProjection.mainThreadID, itemLimit: limits.snapshotItems,
            beforeOrdinal: nil, maxBytes: min(firstPageBytes ?? limits.frameBytes, limits.frameBytes), carryOpen: true)
        let fitted = AgentEventsRPC.fit(
            snapshot, frameBytes: limits.frameBytes, keepOne: false,
            openBytes: min(limits.openItemBytes, limits.frameBytes / 4))
        let result: [String: JSONValue] = [
            "session_id": .string(session.uuidString),
            "mode": .string("snapshot"),
            "high_water": .int(Int(snapshot.snapshotSessionSeq)),
            "pruned_through": .int(Int(snapshot.prunedThrough)),
            "snapshot": .object(fitted),
        ]
        return (result, snapshot.snapshotSessionSeq)
    }

    private func encodedSize(_ result: [String: JSONValue]) -> Int {
        // The response's envelope is a few dozen bytes; leave room for it.
        ((try? encoder.encode(result))?.count ?? Int.max - 64) + 64
    }

    // MARK: - Subscriptions

    private func isCurrent(_ subscription: Subscription) -> Bool {
        subscriptions[subscription.session]?[subscription.connection] === subscription
    }

    private func remove(_ subscription: Subscription) {
        subscription.close()
        guard isCurrent(subscription) else { return }
        subscriptions[subscription.session]?[subscription.connection] = nil
        if subscriptions[subscription.session]?.isEmpty == true { subscriptions[subscription.session] = nil }
    }

    /// One connection following one session.
    private final class Subscription {
        let token = UUID()
        let connection: UUID
        let session: UUID
        let send: Send
        let backlog = Backlog()
        /// False while the subscribe is reading the store.
        var live = false
        var closed = false
        /// Published while the subscribe was reading the store.
        var buffered: [AgentRuntimeEvent] = []
        /// The highest `session_seq` sent or waiting to be.
        var queuedSeq: Int64 = 0
        /// The `session_seq` of the last frame sent, or the opening's mark.
        var sentSeq: Int64 = 0
        /// Running-item snapshots waiting out the coalescing window.
        var pending: [AgentRuntimeEvent] = []
        var window: Task<Void, Never>?
        var windowGeneration = 0
        /// The last snapshot sent of each running item, for text deltas.
        var items: [String: AgentRuntimeItem] = [:]

        init(connection: UUID, session: UUID, send: @escaping Send) {
            self.connection = connection
            self.session = session
            self.send = send
        }

        func close() {
            closed = true
            window?.cancel()
            window = nil
            pending = []
            buffered = []
        }
    }

    /// A subscriber's frames handed to the writer and not yet written.
    final class Backlog: @unchecked Sendable {
        private let lock = NSLock()
        private var frames = 0
        private var bytes = 0

        var current: (frames: Int, bytes: Int) { lock.withLock { (frames, bytes) } }

        func add(_ size: Int) {
            lock.withLock {
                frames += 1
                bytes += size
            }
        }

        func remove(_ size: Int) {
            lock.withLock {
                frames = max(0, frames - 1)
                bytes = max(0, bytes - size)
            }
        }
    }

    // MARK: - Wire shapes

    private struct EventFrame: Encodable {
        let jsonrpc = "2.0"
        let method = AgentEventHub.eventMethod
        let params: Params

        // swiftlint:disable:next nesting
        struct Params: Encodable {
            let session_id: String
            let session_seq: Int64
            let prev_session_seq: Int64
            let event: AgentRuntimeEvent
        }
    }

    private struct DeltaFrame: Encodable {
        let jsonrpc = "2.0"
        let method = AgentEventHub.deltaMethod
        let params: Params

        // swiftlint:disable:next nesting
        struct Params: Encodable {
            let session_id: String
            let session_seq: Int64
            let prev_session_seq: Int64
            let item_id: String
            let offset: Int
            let text: String
        }
    }

    private struct ResetFrame: Encodable {
        let jsonrpc = "2.0"
        let method = AgentEventHub.resetMethod
        let params: Params

        // swiftlint:disable:next nesting
        struct Params: Encodable {
            let session_id: String
            let reason: String
        }
    }
}
