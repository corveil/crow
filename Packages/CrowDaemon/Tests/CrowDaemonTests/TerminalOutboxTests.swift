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
        private var count = 0
        private var ended = false
        private var task: Task<Void, Never>?

        init(_ outbox: TerminalOutbox) {
            task = Task { [weak self] in
                while let frame = await outbox.next() { self?.take(frame) }
                self?.end()
            }
        }
        private func take(_ frame: Data) {
            lock.withLock {
                frames.append(frame)
                count += frame.count
            }
        }
        private func end() { lock.withLock { ended = true } }
        var sent: [Data] { lock.withLock { frames } }
        var bytes: Int { lock.withLock { count } }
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

    /// Little is in flight, so the page's pings get through and nothing else ends
    /// this queue. It has to be seen to, and only where it may be dropped.
    @Test func onlyAShellThatAcksCountsAsFarBehind() async {
        func outbox(limited: Bool, acks: Bool) -> TerminalOutbox {
            let outbox = TerminalOutbox(maxBacklog: 20 * 4096)
            outbox.limited = limited
            if acks { outbox.acked(0) }
            return outbox
        }
        let shell = outbox(limited: true, acks: true)
        for _ in 0..<20 { shell.append(Self.chunk) }
        #expect(!shell.isFarBehind)
        shell.append(Self.chunk)
        #expect(shell.isFarBehind)
        #expect(shell.skipBacklog())
        #expect(!shell.isFarBehind)
        for other in [outbox(limited: false, acks: true), outbox(limited: true, acks: false)] {
            for _ in 0..<100 { other.append(Self.chunk) }
            #expect(!other.isFarBehind)
            #expect(!other.canSkip)
        }
    }

    /// Whoever the client is, and whatever it says, its queue ends.
    @Test(arguments: [true, false])
    func aQueueThatReachesTheHardLimitIsGivenUp(limited: Bool) async {
        let outbox = TerminalOutbox(hardLimit: 20 * 4096)
        outbox.limited = limited
        outbox.append(Data(count: 1_000_000), live: false) // a replay doesn't count
        for _ in 0..<20 { outbox.append(Self.chunk) }
        #expect(!outbox.overflowed)
        outbox.append(Self.chunk)
        #expect(outbox.overflowed)
        outbox.append(Self.chunk)
        #expect(await outbox.next() == nil)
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

    /// Wait until `next` has taken all it may.
    private func settle(_ outbox: TerminalOutbox, _ writer: Writer, _ appended: Int) async {
        for _ in 0..<1_000_000 {
            if outbox.isHolding || writer.bytes == appended { return }
            await Task.yield()
        }
        Issue.record("the writer never came to rest")
    }

    /// An endless flood over a link simulated on the test's clock: one frame at
    /// a time at `rate`, each ack back one round trip after its frame left.
    /// Returns bytes acked and the most in flight, for each second.
    private func flood(
        rate: Double, seconds: Int, roundTrip: (Double) -> Double
    ) async -> (acked: [Int], inFlight: [Int]) {
        let clock = Clock()
        let outbox = TerminalOutbox(ackPatience: 1000, now: { clock.now })
        outbox.limited = true
        outbox.acked(0)
        let writer = Writer(outbox)
        var arrives: [(at: Double, total: Int)] = []
        var (appended, seen, acked, linkFree) = (0, 0, 0, 0.0)
        var ackedIn = [Int](repeating: 0, count: seconds), most = ackedIn
        while clock.now < Double(seconds) {
            while appended < seen + TerminalOutbox.maxWindow / 2 {
                outbox.append(Self.chunk)
                appended += 4096
            }
            await settle(outbox, writer, appended)
            let bytes = writer.bytes
            while seen < bytes {
                seen += 4096
                linkFree = max(linkFree, clock.now) + 4096 / rate
                arrives.append((max(linkFree + roundTrip(clock.now), arrives.last?.at ?? 0), seen))
            }
            most[Int(clock.now)] = max(most[Int(clock.now)], seen - acked)
            let next = arrives.removeFirst()
            clock.advance(max(0, next.at - clock.now))
            guard clock.now < Double(seconds) else { break }
            ackedIn[Int(clock.now)] += next.total - acked
            acked = next.total
            outbox.acked(acked)
        }
        outbox.close()
        return (ackedIn, most)
    }

    /// The window follows the link: about 0.2 s plus a round trip of output.
    @Test(arguments: [(50_000.0, 0.15, 16_384), (200_000.0, 0.15, 70_000), (4_000_000.0, 0.15, 1_400_000)])
    func theWindowFitsTheLink(rate: Double, roundTrip: Double, expected: Int) async {
        let (acked, inFlight) = await flood(rate: rate, seconds: 10) { _ in roundTrip }
        for second in 4..<10 {
            #expect(inFlight[second] <= expected * 3 / 2)
            #expect(Double(acked[second]) >= rate * 0.85, "the link is kept busy")
        }
    }

    /// A link that starts to answer later looks like one with a long queue. The
    /// window must not shrink for good: it is measured afresh.
    @Test(arguments: [0.2, 0.3, 0.5])
    func theWindowRecoversWhenTheRoundTripGrows(_ later: Double) async {
        let (acked, inFlight) = await flood(rate: 1_000_000, seconds: 14) { $0 < 3 ? 0.02 : later }
        for second in 10..<14 {
            #expect(acked[second] >= 800_000)
            #expect(Double(inFlight[second]) <= 1_000_000 * (later + 0.2) * 3 / 2)
        }
    }

    /// Someone opens a shell that is already flooding, to stop it. The replay is
    /// one message, so for seconds there is nothing to ack.
    @Test func aFloodIsHeldBackDuringTheFirstReplay() async {
        let clock = Clock()
        let outbox = TerminalOutbox(ackPatience: 0.05, now: { clock.now })
        let writer = Writer(outbox)
        outbox.acked(0)
        outbox.limited = true
        let replay = Data(count: 25_000) // a second, at the slowest link allowed for
        outbox.append(replay, live: false)
        for _ in 0..<100 { outbox.append(Self.chunk) }
        let held = replay.count + TerminalOutbox.firstWindow
        #expect(await until { writer.bytes == held })
        // Longer than the patience, but not than the replay may take.
        clock.advance(0.5)
        outbox.append(Self.chunk)
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(writer.bytes == held)
        #expect(outbox.skipBacklog())
        #expect(await until { writer.sent.last == TerminalOutbox.cancelSequence })
        // A replay that never arrives holds nothing for ever.
        for _ in 0..<100 { outbox.append(Self.chunk) }
        clock.advance(2)
        #expect(await until { writer.bytes == held + 1 + 100 * 4096 })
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
