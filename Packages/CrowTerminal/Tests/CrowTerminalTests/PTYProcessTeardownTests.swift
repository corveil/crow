#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import Foundation
import Testing
@testable import CrowTerminal

/// Teardown closes the PTY master first, then signals and reaps the child.
/// The other order froze every client of the tmux server for the length of the
/// kill grace period, each time one terminal closed.
///
/// Never the app's tmux server, only a private one on a temp socket (ADR 0012).
///
/// Serialized, tmux test included: Linux can't spawn with every other descriptor
/// closed, so a child started at the same instant could inherit another test's
/// master and keep that PTY open.
@Suite("PTYProcess teardown", .serialized)
struct PTYProcessTeardownTests {
    enum Release: CaseIterable, Sendable { case terminate, dropLastReference }

    /// Asserts the order itself: the child's TERM handler writes to its
    /// terminal, which only succeeds while the master is still open. It tries a
    /// few times, because a process being spawned anywhere else in this one
    /// holds a copy of the master until its exec, a few milliseconds at most.
    /// In the wrong order the master stays open for the whole grace period.
    @Test(arguments: Release.allCases)
    func theMasterIsClosedBeforeTheChildIsSignalled(_ release: Release) throws {
        let report = NSTemporaryDirectory() + "crow-pty-order-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: report) }
        let client = try Client(command: """
            trap '' HUP
            trap 'state=open
                for i in 1 2 3 4 5 6 7 8 9 10; do
                    /bin/echo x 2>/dev/null || { state=closed; break; }
                    sleep 0.01
                done
                echo $state > "\(report)"; exit 0' TERM
            \(Client.announce)
            while :; do sleep 0.01; done
            """)
        let pid = try client.childPID()
        client.release(release)
        #expect(waitUntil { isGone(pid) })
        let state = try String(contentsOfFile: report, encoding: .utf8)
        #expect(state.trimmingCharacters(in: .whitespacesAndNewlines) == "closed")
    }

    @Test(arguments: Release.allCases)
    func aChildThatIgnoresHangupAndTermIsStillKilledAndReaped(_ release: Release) throws {
        let client = try Client(command: """
            trap '' HUP TERM
            \(Client.announce)
            while :; do sleep 0.05; done
            """)
        let pid = try client.childPID()
        client.release(release)
        #expect(waitUntil { isGone(pid) })
        #expect(client.exits.isEmpty)
    }

    #if canImport(Darwin)
    // macOS only: on Linux `onExit` sometimes never arrives after a natural
    // exit, with or without the teardown order this suite is about.
    @Test func aNaturalExitDeliversItsLastOutputAndFiresOnExitOnce() throws {
        let client = try Client(command: "\(Client.announce); printf LAST-WORDS; exit 7")
        let pid = try client.childPID()
        #expect(waitUntil { !client.exits.isEmpty })
        #expect(client.text.contains("LAST-WORDS"))
        #expect(isGone(pid))
        client.pty?.terminate()
        client.pty?.terminate()
        client.pty?.write("late")
        usleep(100_000)
        #expect(client.exits == [7])
    }
    #endif

    @Test func terminateIsSafeToRepeatAndNeverFiresOnExit() throws {
        let client = try Client(command: "\(Client.announce); exec cat")
        let pid = try client.childPID()
        client.pty?.terminate()
        client.pty?.terminate()
        client.pty?.write("late")
        client.pty?.resize(rows: 10, cols: 10)
        #expect(waitUntil { isGone(pid) })
        client.pty?.terminate()
        usleep(100_000)
        #expect(client.exits.isEmpty)
    }

    /// Started from a task, as crowd's `/terminal` does. Those threads block most
    /// signals, and a child that inherits that never hears of a resize.
    @Test func aChildStartedFromATaskHearsOfAResize() async throws {
        let client = try await Task.detached {
            try Client(command: """
                trap 'echo "size=$(stty size)"' WINCH
                \(Client.announce)
                while :; do sleep 0.01; done
                """)
        }.value
        _ = try client.childPID()
        client.pty?.resize(rows: 31, cols: 97)
        #expect(waitUntil { client.text.contains("size=31 97") })
        client.release(.terminate)
    }

    /// The size stays as it was, so only the signal can tell the child.
    @Test func redrawTellsTheChildAndIsSafeAroundItsLife() throws {
        PTYProcess(deliverOnMainQueue: false).redraw()
        let client = try Client(command: """
            trap 'echo "redraw=$(stty size)"' WINCH
            \(Client.announce)
            while :; do sleep 0.01; done
            """)
        let pid = try client.childPID()
        #expect(!client.text.contains("redraw="))
        client.pty?.redraw()
        #expect(waitUntil { client.text.contains("redraw=24 80") })
        client.pty?.terminate()
        client.pty?.redraw()
        #expect(waitUntil { isGone(pid) })
        client.pty?.redraw()
    }

    @Test func terminateBeforeStartDoesNothing() throws {
        let pty = PTYProcess(deliverOnMainQueue: false)
        pty.terminate()
        pty.write("early")
        pty.resize(rows: 10, cols: 10)
    }

    /// 200 PTYs, half closed by `terminate()` and half by dropping the last
    /// reference, with writes and resizes queued around the close.
    @Test func twoHundredOpenCloseCyclesLeakNoDescriptorsOrZombies() throws {
        let before = openPTYMasters()
        var pids: [pid_t] = []
        for _ in 0..<10 {
            let clients = try (0..<20).map { _ in
                try Client(command: "\(Client.announce); exec cat")
            }
            for client in clients { pids.append(try client.childPID()) }
            for (index, client) in clients.enumerated() {
                client.pty?.write("before\n")
                if index.isMultiple(of: 2) {
                    client.pty?.terminate()
                    client.pty?.write("after\n")
                    client.pty?.resize(rows: 10, cols: 10)
                }
                client.release(.dropLastReference)
            }
        }
        #expect(pids.count == 200)
        #expect(waitUntil { pids.allSatisfy(isGone) }, "every child is reaped")
        // Another suite may hold a PTY or two of its own at this moment.
        #expect(waitUntil { openPTYMasters() <= before + 5 },
                "\(before) PTY masters before, \(openPTYMasters()) after")
    }

    /// The freeze itself: client A must keep answering while client B of the
    /// same tmux server closes under a flood of output.
    @Test(.enabled(if: discoveredTmuxBinary != nil))
    func closingOneTmuxClientDoesNotFreezeTheOthers() throws {
        let id = UUID().uuidString.prefix(8).lowercased()
        let server = TmuxController(
            tmuxBinary: discoveredTmuxBinary!,
            socketPath: NSTemporaryDirectory() + "crow-close-\(id).sock",
            sessionName: "close")
        defer {
            server.killServer()
            #expect(waitUntil { !server.hasSession() }, "the private server is gone")
            try? FileManager.default.removeItem(atPath: server.socketPath)
        }
        // Started over a PTY, not with `newSessionDetached`: Foundation on Linux
        // waits for the daemonized server to exit as well, so that call hangs.
        let boot = try Client(command: """
            exec '\(server.tmuxBinary)' -S '\(server.socketPath)' -f /dev/null \
                new-session -d -s close /bin/cat \\; set-option -g status off
            """)
        #expect(waitUntil { boot.exits == [0] }, "the private tmux server is up: \(boot.text)")
        let flood = try server.newWindow(
            command: "/usr/bin/yes \(String(repeating: "x", count: 70))")

        /// Its own grouped session, as each `/terminal` connection has.
        func attach(_ name: String, window: Int) throws -> Client {
            _ = try server.run(["new-session", "-d", "-t", "close", "-s", name])
            _ = try server.run(["select-window", "-t", "\(name):\(window)"])
            return try Client(command:
                "exec '\(server.tmuxBinary)' -S '\(server.socketPath)' attach-session -t \(name)")
        }

        let a = try attach("a", window: 0)
        defer { a.release(.terminate) }
        #expect(waitUntil { a.echo() != nil }, "client A is attached and echoing")

        var worstPerClose: [TimeInterval] = []
        for round in 0..<5 {
            let b = try attach("b\(round)", window: flood)
            #expect(waitUntil { !b.text.isEmpty }, "client B is attached and painted")
            usleep(200_000)
            b.release(.terminate)
            // The freeze began at the signal and ended at the SIGKILL, so watch
            // for longer than the grace period.
            let end = Date().addingTimeInterval(killGrace * 1.5)
            var worst: TimeInterval = 0
            while Date() < end {
                worst = max(worst, a.echo() ?? .infinity)
                usleep(20_000)
            }
            worstPerClose.append(worst)
        }
        // With the freeze, no close can beat the grace period, so the quickest
        // of five separates the two and a loaded machine can't fail it.
        #expect(worstPerClose.min()! < killGrace / 2,
                "worst echo on A after each close of B: \(worstPerClose)")
    }
}

// MARK: - Helpers

private let killGrace = TimeInterval(PTYProcess.killGraceMilliseconds) / 1000

/// One PTY and everything it has reported.
private final class Client: @unchecked Sendable {
    /// Printed by a test's shell command so the test knows its pid, and that
    /// the traps above it are installed.
    static let announce = "echo \"pid=$$;\""

    private final class Log: @unchecked Sendable {
        let changed = NSCondition()
        var bytes = Data()
        var exits: [Int32] = []
    }

    private(set) var pty: PTYProcess?
    private let log = Log()

    init(command: String) throws {
        let pty = PTYProcess(deliverOnMainQueue: false)
        let log = log
        pty.onOutput = { data in
            log.changed.lock()
            // Only the start is read as text. Dropping the rest keeps a flood small.
            if log.bytes.count < 1 << 16 { log.bytes.append(data) }
            log.changed.broadcast()
            log.changed.unlock()
        }
        pty.onExit = { code in
            log.changed.lock()
            log.exits.append(code)
            log.changed.unlock()
        }
        try pty.start(command: command, workingDirectory: nil, initialSize: (rows: 24, cols: 80))
        self.pty = pty
    }

    var text: String {
        log.changed.lock(); defer { log.changed.unlock() }
        return String(decoding: log.bytes, as: UTF8.self)
    }

    var exits: [Int32] {
        log.changed.lock(); defer { log.changed.unlock() }
        return log.exits
    }

    func childPID() throws -> pid_t {
        #expect(waitUntil { self.text.contains(";") })
        let digits = text.components(separatedBy: "pid=").last?.prefix { $0.isNumber }
        return try #require(digits.flatMap { pid_t(String($0)) })
    }

    func release(_ how: PTYProcessTeardownTests.Release) {
        if how == .terminate { pty?.terminate() }
        pty = nil
    }

    /// Type one key and time the pane echoing it. Nil after 5 s without one.
    func echo() -> TimeInterval? {
        let key = UInt8(ascii: "Z")
        log.changed.lock(); defer { log.changed.unlock() }
        log.bytes.removeAll()
        let started = Date()
        pty?.write("Z")
        while !log.bytes.contains(key) {
            guard log.changed.wait(until: started.addingTimeInterval(5)) else { return nil }
        }
        return Date().timeIntervalSince(started)
    }
}

private func waitUntil(_ seconds: TimeInterval = 20, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        usleep(10_000)
    }
    return condition()
}

/// True once `pid` has exited and been reaped: a zombie still answers signal 0.
private func isGone(_ pid: pid_t) -> Bool {
    kill(pid, 0) == -1 && errno == ESRCH
}

/// Descriptors of this process that are PTY masters.
private func openPTYMasters() -> Int {
    (0..<4096).filter { fd in
        #if canImport(Glibc)
        // Swift's Glibc module has no `ptsname`.
        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(fd)")
        return target?.hasSuffix("ptmx") == true
        #else
        return ptsname(Int32(fd)) != nil
        #endif
    }.count
}
