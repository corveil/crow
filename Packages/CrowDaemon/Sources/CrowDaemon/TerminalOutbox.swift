import Foundation
import NIOCore

/// The output one `/terminal` browser has still to get, in order.
///
/// On a slow link a flood of output queues up, and Ctrl-C only shows once all of
/// it has arrived. Here the queue can be thrown away instead (`skipBacklog`), but
/// only what crowd still holds: bytes handed to the socket sit in the kernel and
/// on the network path and have to arrive. So for a shell, crowd hands over no
/// more than the link carries in about its round trip plus `queueDelay`, going by
/// the page's `ack`s. The rest waits here.
///
/// Holding back loses nothing and never stops the PTY from being read. Only
/// `skipBacklog` drops output, and only for a client that is `limited` and has
/// acked. Any other client gets every byte as fast as the socket takes it.
///
/// The queue has an end for every client. A shell that `isFarBehind` is skipped
/// forward. One that can't be, or doesn't answer, is given up at `hardLimit`.
final class TerminalOutbox: @unchecked Sendable {
    /// Least in flight, whatever the link. Must stay well above `ackSize`, or the
    /// page would wait for output that is held back here.
    static let minWindow = 16 * 1024
    /// The page's `TERM_ACK_BYTES`: less than this may stay unacked.
    static let ackSize = 4096
    /// In flight until the link has been measured.
    static let firstWindow = 64 * 1024
    static let maxWindow = 16 * 1024 * 1024
    /// Time the in-flight output may wait behind other output. More keeps a
    /// link with a varying speed busy, less makes Ctrl-C quicker.
    static let queueDelay: TimeInterval = 0.2
    /// Held this long without an ack, output goes out as if there were no limit,
    /// until the next ack. A page that stopped acking must not freeze.
    static let ackPatience: TimeInterval = 10
    /// A crowd frame is one message and can't be acked in part. While one is in
    /// flight, the patience also covers its length at this speed.
    static let slowestLink = 25_000.0
    /// How long the shortest round trip counts. Then a little of what is in
    /// flight drains and it is measured again. A link that got slower to answer
    /// would otherwise look like a full queue, and the window would shrink for
    /// as long as output kept coming.
    static let roundTripAge: TimeInterval = 2
    /// A smaller backlog isn't worth a full redraw. Fast links stay below it.
    static let minSkip = 16 * 1024
    /// A shell's page this far behind is skipped forward without a Ctrl-C. Its
    /// pings get through, because little is in flight, so nothing else would end
    /// this queue: a program that prints faster than the link carries grew it for
    /// as long as it ran. About 100,000 lines of log, twice what tmux keeps.
    static let maxBacklog = 8 * 1024 * 1024
    /// Live output queued for any one client. Past it the queue is dropped and
    /// the socket closed, and the page connects again and gets what tmux has.
    static let hardLimit = 64 * 1024 * 1024
    /// Reads are often a few bytes each. Queued ones are joined up to this size:
    /// as frames of their own they cost far more memory than their text.
    static let frameSize = 4096
    /// CAN: ends an escape sequence the skip may have cut in half. No other
    /// output crowd sends holds one, so the page also knows lines are missing.
    static let cancelSequence = Data([0x18])

    private struct Item {
        var data: Data
        /// Printed by the pane, so tmux can draw it again. False for crowd's own
        /// frames (a replay, the mouse modes): those are never skipped, and don't
        /// count against the window, or the prompt behind a 3 MB replay would
        /// wait for the replay's ack as well.
        let live: Bool
    }

    /// One frame handed to the socket and not yet acked.
    private struct Sent {
        let end: Int
        let liveEnd: Int
        let at: TimeInterval
        let ackedBefore: Int
        /// No big crowd frame was on its way, which would have delayed this one.
        let timesTheLink: Bool
    }

    private let now: @Sendable () -> TimeInterval
    private let ackPatience: TimeInterval
    private let maxBacklog: Int
    private let hardLimit: Int
    private let lock = NSLock()
    private var queue = CircularBuffer<Item>()
    private var queuedLive = 0
    private var finished = false
    private var closed = false
    private var _overflowed = false
    private var waiter: CheckedContinuation<Data?, Never>?

    private var _limited = false
    private var _joinsReads = true
    private var sentTotal = 0
    private var sentLive = 0
    private var ackedTotal = 0
    private var ackedLive = 0
    private var inFlight = CircularBuffer<Sent>()
    /// The page has acked at least once. An older page never does.
    private var acks = false
    private var window = TerminalOutbox.firstWindow
    private var rate = 0.0
    private var roundTrip: TimeInterval?
    private var roundTripAt: TimeInterval = 0
    /// Holding until less is in flight, to measure the round trip again.
    private var draining = false
    /// Little was in flight here, so the next frame sent past this point gives
    /// the round trip afresh, also when it has become longer.
    private var measureFrom: Int? = 0

    private var heldSince: TimeInterval?
    private var lastAck: TimeInterval = 0
    private var outOfPatience = false
    private var patienceTimer = false

    init(
        ackPatience: TimeInterval = TerminalOutbox.ackPatience,
        maxBacklog: Int = TerminalOutbox.maxBacklog,
        hardLimit: Int = TerminalOutbox.hardLimit,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.ackPatience = ackPatience
        self.maxBacklog = maxBacklog
        self.hardLimit = hardLimit
        self.now = now
    }

    /// Whether this client may be held back and skipped. True only while it
    /// shows a shell: an agent's page never fetches history again (CROW-1048),
    /// so what it misses is gone for good.
    var limited: Bool {
        get { lock.withLock { _limited } }
        set { change { _limited = newValue } }
    }

    /// Whether queued reads are joined. Off while the view is recorded, so the
    /// recording keeps the frames it always had.
    var joinsReads: Bool {
        get { lock.withLock { _joinsReads } }
        set { change { _joinsReads = newValue } }
    }

    /// Whether a frame is waiting for the page's ack.
    var isHolding: Bool { lock.withLock { heldSince != nil } }

    /// Whether `skipBacklog` would drop anything.
    var canSkip: Bool { lock.withLock { mayDrop && queuedLive > Self.minSkip } }

    /// Whether the page is so far behind that it should be skipped forward.
    var isFarBehind: Bool { lock.withLock { mayDrop && queuedLive > maxBacklog } }

    /// Whether the queue reached `hardLimit` and was given up.
    var overflowed: Bool { lock.withLock { _overflowed } }

    private var mayDrop: Bool { _limited && acks && !closed }

    func append(_ data: Data, live: Bool = true) {
        change {
            guard !closed else { return }
            if live { queuedLive += data.count }
            guard queuedLive <= hardLimit else {
                _overflowed = true
                discardAll()
                return
            }
            if _joinsReads, live, let last = queue.last, last.live, last.data.count + data.count <= Self.frameSize {
                queue[queue.index(before: queue.endIndex)].data.append(data)
            } else {
                queue.append(Item(data: data, live: live))
            }
        }
    }

    /// No more output: `next` returns nil once the queue is empty.
    func finish() { change { finished = true } }

    /// Drop everything and end `next` now.
    func close() { change { discardAll() } }

    private func discardAll() {
        closed = true
        queue.removeAll()
        queuedLive = 0
    }

    /// The next frame to send, or nil when there are none to come. Waits while
    /// the queue is empty or held back. One caller at a time.
    func next() async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                change { waiter = continuation }
            }
        } onCancel: {
            close()
        }
    }

    /// The page has received `total` bytes of output on this socket so far. A
    /// running total, so a lost or repeated ack does no harm. A page says 0 when
    /// it connects: that it acks is known before the first replay has arrived.
    func acked(_ total: Int) {
        change {
            if total == 0 { acks = true }
            let total = min(total, sentTotal)
            guard total > ackedTotal else { return }
            let time = now()
            ackedTotal = total
            lastAck = time
            outOfPatience = false
            acks = true
            var newest: Sent?
            while let first = inFlight.first, first.end <= total { newest = inFlight.removeFirst() }
            // Nothing was tracked before the first ack. Count what is still out
            // as live: too much for a moment, never too little.
            ackedLive = newest?.liveEnd ?? max(ackedLive, sentLive - (sentTotal - total))
            if let newest { measure(newest, at: time) }
        }
    }

    /// Size the window: the link's speed times its round trip plus `queueDelay`.
    private func measure(_ frame: Sent, at time: TimeInterval) {
        let elapsed = max(time - frame.at, 0.000_1)
        let sample = Double(ackedTotal - frame.ackedBefore) / elapsed
        // One slow sample is often only output that came slowly.
        rate = max(sample, rate * 0.9)
        let isFresh = measureFrom.map { frame.end > $0 } ?? false
        if frame.timesTheLink, isFresh || elapsed <= roundTrip ?? .infinity {
            roundTrip = elapsed
            roundTripAt = time
            if isFresh { measureFrom = nil }
        }
        let wanted = rate * ((roundTrip ?? 0) + Self.queueDelay)
        window = Int(min(max(wanted, Double(Self.minWindow)), Double(Self.maxWindow)))
    }

    /// Throw away the live output that hasn't been handed to the socket. Returns
    /// false, and drops nothing, when this client isn't limited or there is too
    /// little to matter. After true the caller must make tmux draw the screen
    /// and its modes again, since the dropped bytes changed both.
    func skipBacklog() -> Bool {
        lock.lock()
        guard mayDrop, queuedLive > Self.minSkip else {
            lock.unlock()
            return false
        }
        queue = CircularBuffer(queue.filter { !$0.live })
        queue.append(Item(data: Self.cancelSequence, live: false))
        queuedLive = 0
        lock.unlock()
        change {}
        return true
    }

    /// Change state under the lock, then hand `next` its frame if there is one.
    private func change(_ body: () -> Void) {
        lock.lock()
        body()
        let ready = takeReady()
        lock.unlock()
        ready?()
    }

    private func takeReady() -> (() -> Void)? {
        guard let waiter else { return nil }
        if closed || (finished && queue.isEmpty) {
            self.waiter = nil
            return { waiter.resume(returning: nil) }
        }
        guard let first = queue.first else { return nil }
        guard !mustHold(first) else {
            hold()
            return nil
        }
        heldSince = nil
        self.waiter = nil
        queue.removeFirst()
        send(first)
        return { waiter.resume(returning: first.data) }
    }

    private func mustHold(_ item: Item) -> Bool {
        guard item.live, _limited, acks, !outOfPatience else {
            draining = false
            return false
        }
        if draining {
            // A little less than the link holds: no queue, and hardly idle.
            let enough = max(Self.ackSize, Int(rate * (roundTrip ?? 0) * 0.75))
            if sentTotal - ackedTotal >= enough, crowdInFlight < Self.ackSize { return true }
            draining = false
            measureFrom = sentTotal
        }
        guard sentLive - ackedLive >= window else { return false }
        draining = measureFrom == nil && now() - roundTripAt > Self.roundTripAge && crowdInFlight < Self.ackSize
        return true
    }

    /// Bytes of crowd's own frames handed over and not acked.
    private var crowdInFlight: Int { max(0, (sentTotal - sentLive) - (ackedTotal - ackedLive)) }

    private func send(_ item: Item) {
        // Nothing much in flight: the next ack times the bare round trip, so a
        // link that changed is measured afresh.
        if sentTotal - ackedTotal < Self.ackSize { measureFrom = sentTotal }
        sentTotal += item.data.count
        if item.live {
            sentLive += item.data.count
            queuedLive -= item.data.count
        }
        if acks {
            inFlight.append(Sent(end: sentTotal, liveEnd: sentLive, at: now(), ackedBefore: ackedTotal,
                                 timesTheLink: crowdInFlight < Self.ackSize))
        }
    }

    private func hold() {
        if heldSince == nil { heldSince = now() }
        guard !patienceTimer else { return }
        patienceTimer = true
        wakeForPatience(after: ackPatience)
    }

    private func wakeForPatience(after seconds: TimeInterval) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0.001) * 1e9))
            self?.checkPatience()
        }
    }

    private func checkPatience() {
        change {
            guard !closed, let heldSince else {
                patienceTimer = false
                return
            }
            let left = max(heldSince, lastAck) + ackPatience + Double(crowdInFlight) / Self.slowestLink - now()
            if left > 0 {
                wakeForPatience(after: left)
            } else {
                patienceTimer = false
                outOfPatience = true
            }
        }
    }
}
