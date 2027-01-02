import Foundation
import Testing
@testable import CrowDaemon

/// What crowd holds back from a slow `/terminal` link, and when it lets go.
@Suite(.timeLimit(.minutes(1))) struct TerminalOutboxTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds = 0.0
        var now: Double { lock.withLock { seconds } }
        func advance(_ by: Double) { lock.withLock { seconds += by } }
    }

    private static let chunk = Data(repeating: UInt8(ascii: "x"), count: 4096)

    /// The writer: takes frames as `outputTask` does and counts them.
    private final class Writer: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = []
        private var ended = false
        private var task: Task<Void, Never>?

        init(_ outbox: TerminalOutbox) {
            task = Task { [weak self] in
                while let frame = await outbox.next() { self?.take(frame) }
                self?.end()
            }
        }
        private func take(_ frame: Data) { lock.withLock { frames.append(frame) } }
        private func end() { lock.withLock { ended = true } }
        var sent: [Data] { lock.withLock { frames } }
        var bytes: Int { sent.reduce(0) { $0 + $1.count } }
        var isDone: Bool { lock.withLock { ended } }
        func cancel() { task?.cancel() }
    }

    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<2000 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    /// A shell whose page has acked its first 4 KB, with `chunks` more queued.
    private func flooded(
        chunks: Int, patience: Double = 1000, clock: Clock = Clock()
    ) async -> (TerminalOutbox, Writer) {
        let outbox = TerminalOutbox(ackPatience: patience, now: { clock.now })
        let writer = Writer(outbox)
        outbox.limited = true
        outbox.append(Self.chunk)
        #expect(await until { writer.bytes == 4096 })
        outbox.acked(4096)
        for _ in 0..<chunks { outbox.append(Self.chunk) }
        return (outbox, writer)
    }

    @Test func aShellGetsOneWindowUntilItAcks() async {
        let (outbox, writer) = await flooded(chunks: 100)
        #expect(await until { writer.bytes == 4096 + TerminalOutbox.firstWindow })
        // Nothing can be sent now, whatever the order things run in.
        outbox.append(Self.chunk)
        #expect(writer.bytes == 4096 + TerminalOutbox.firstWindow)
        // Every ack lets more go, and in the end all of it arrives.
        #expect(await until {
            outbox.acked(writer.bytes)
            return writer.bytes == 102 * 4096
        })
    }

    /// Joined while they wait, whole and in order, and never with crowd's own
    /// frames. A recorded view gets them as they were read.
    @Test func smallReadsAreJoinedWhileTheyWait() async {
        func frames(joined: Bool) async -> [Data] {
            let outbox = TerminalOutbox()
            outbox.joinsReads = joined
            for i in 0..<1000 { outbox.append(Data(String(format: "L%04d ", i).utf8)) }
            outbox.append(Data("replay".utf8), live: false)
            outbox.append(Data("after".utf8))
            outbox.finish()
            let writer = Writer(outbox)
            #expect(await until { writer.isDone })
            return writer.sent
        }
        let recorded = await frames(joined: false)
        let plain = await frames(joined: true)
        #expect(recorded.count == 1002)
        #expect(plain.count == 4, "6,000 bytes in two frames, the replay, and what follows it")
        #expect(plain.allSatisfy { $0.count <= TerminalOutbox.frameSize })
        #expect(plain.reduce(Data(), +) == recorded.reduce(Data(), +))
    }

    @Test func aPageThatNeverAcksIsNotHeldBack() async {
        let outbox = TerminalOutbox()
        let writer = Writer(outbox)
        outbox.limited = true
        for _ in 0..<500 { outbox.append(Self.chunk) }
        #expect(await until { writer.bytes == 500 * 4096 })
        #expect(!outbox.skipBacklog())
    }

    @Test func anAgentIsNeitherHeldBackNorSkipped() async {
        let (outbox, writer) = await flooded(chunks: 100)
        #expect(await until { writer.bytes == 4096 + TerminalOutbox.firstWindow })
        // The same socket moves to an agent's window: what was held goes out.
        outbox.limited = false
        #expect(await until { writer.bytes == 101 * 4096 })
        outbox.append(Self.chunk)
        #expect(!outbox.skipBacklog())
        #expect(await until { writer.bytes == 102 * 4096 })
    }

    @Test func skippingDropsWhatIsQueuedAndNothingElse() async {
        let (outbox, writer) = await flooded(chunks: 100)
        #expect(await until { writer.bytes == 4096 + TerminalOutbox.firstWindow })
        let replay = Data("replay".utf8)
        outbox.append(replay, live: false)
        outbox.append(Self.chunk)
        #expect(outbox.skipBacklog())
        outbox.append(Data("prompt".utf8))
        // crowd's own frames go out although the window is full. The prompt
        // waits for an ack, and then comes straight after them.
        #expect(await until { writer.sent.last == TerminalOutbox.cancelSequence })
        outbox.acked(writer.bytes)
        #expect(await until { writer.sent.last == Data("prompt".utf8) })
        #expect(writer.sent.suffix(3) == [replay, TerminalOutbox.cancelSequence, Data("prompt".utf8)])
        #expect(writer.sent.count == 1 + TerminalOutbox.firstWindow / 4096 + 3)
    }

    @Test func aSmallBacklogIsLeftAlone() async {
        let (outbox, writer) = await flooded(chunks: 16 + 4)
        #expect(await until { writer.bytes == 4096 + TerminalOutbox.firstWindow })
        #expect(!outbox.skipBacklog())
        outbox.append(Self.chunk)
        #expect(outbox.skipBacklog())
        #expect(!outbox.skipBacklog())
    }

    /// The prompt after a 3 MB replay must not wait for the replay's ack too.
    @Test func aReplayTakesNoneOfTheWindow() async {
        let (outbox, writer) = await flooded(chunks: 0)
        let replay = Data(count: 3_000_000)
        outbox.append(replay, live: false)
        for _ in 0..<4 { outbox.append(Self.chunk) }
        #expect(await until { writer.bytes == 5 * 4096 + replay.count })
    }

    @Test func badAcksAreHarmless() async {
        // Before any output.
        let early = TerminalOutbox()
        early.acked(1 << 40)
        early.acked(-5)
        early.acked(.min)
        early.limited = true
        let first = Writer(early)
        for _ in 0..<100 { early.append(Self.chunk) }
        #expect(await until { first.bytes == 100 * 4096 })

        let (outbox, writer) = await flooded(chunks: 100)
        let held = 4096 + TerminalOutbox.firstWindow
        #expect(await until { writer.bytes == held })
        for bad in [-1, .min, 0, 4096, 100] { outbox.acked(bad) }
        #expect(writer.bytes == held)
        // Too much counts as "all you sent": output flows, as without acks.
        #expect(await until {
            outbox.acked(.max)
            return writer.bytes == 101 * 4096
        })
    }

    /// Acks that stop coming hold output back once, for `ackPatience`.
    @Test func aPageThatStopsAckingIsReleased() async {
        let clock = Clock()
        let (outbox, writer) = await flooded(chunks: 100, patience: 0.05, clock: clock)
        #expect(await until { writer.bytes == 4096 + TerminalOutbox.firstWindow })
        clock.advance(1)
        #expect(await until { writer.bytes == 101 * 4096 })
        for _ in 0..<100 { outbox.append(Self.chunk) }
        #expect(await until { writer.bytes == 201 * 4096 })
        // An ack puts the limit back.
        outbox.acked(writer.bytes)
        for _ in 0..<5000 { outbox.append(Self.chunk) }
        #expect(outbox.skipBacklog())
    }

    /// The window follows the link: about 0.2 s plus a round trip of output.
    @Test(arguments: [(50_000.0, 0.15, 16_384), (200_000.0, 0.15, 70_000), (12_000_000.0, 0.15, 4_200_000)])
    func theWindowFitsTheLink(rate: Double, roundTrip: Double, expected: Int) async {
        let clock = Clock()
        let outbox = TerminalOutbox(ackPatience: 1000, now: { clock.now })
        outbox.limited = true
        // A link simulated on the test's clock: one frame at a time at `rate`,
        // each ack back one round trip after its frame left.
        var arrives: [(at: Double, total: Int)] = []
        var total = 0, linkFree = 0.0, inFlight = 0, most = 0
        outbox.append(Self.chunk)
        _ = await outbox.next()
        outbox.acked(4096)
        total = 4096
        let writer = Writer(outbox)
        var seen = 0
        for _ in 0..<6000 { outbox.append(Self.chunk) }
        for step in 0..<3000 {
            // The writer is idle once the outbox holds.
            #expect(await until { writer.bytes > seen || outbox.isHolding })
            _ = await until { outbox.isHolding || writer.bytes == 6000 * 4096 }
            let now = clock.now
            while seen < writer.bytes {
                seen += 4096
                linkFree = max(linkFree, now) + 4096 / rate
                arrives.append((linkFree + roundTrip, 4096 + seen))
            }
            inFlight = 4096 + seen - total
            if step > 1000 { most = max(most, inFlight) }
            if arrives.isEmpty || seen >= 6000 * 4096 { break }
            let next = arrives.removeFirst()
            clock.advance(max(0, next.at - now))
            total = next.total
            outbox.acked(total)
        }
        #expect(most <= expected * 3 / 2)
        #expect(most >= expected / 2)
    }

    @Test(arguments: ["finish", "close", "cancel"])
    func nextEndsHoweverTheSocketDoes(_ how: String) async {
        let (outbox, writer) = await flooded(chunks: 100)
        #expect(await until { writer.bytes == 4096 + TerminalOutbox.firstWindow })
        switch how {
        case "close": outbox.close()
        case "cancel": writer.cancel()
        default:
            outbox.finish()
            #expect(!writer.isDone) // the last output still counts
            #expect(await until {
                outbox.acked(writer.bytes)
                return writer.bytes == 101 * 4096
            })
        }
        #expect(await until { writer.isDone })
        outbox.append(Self.chunk)
        #expect(await outbox.next() == nil || how == "finish")
    }
}
