import CrowTerminal
import Foundation
import Hummingbird
import HummingbirdTesting
import HummingbirdWebSocket
import HummingbirdWSClient
import HummingbirdWSTesting
import NIOCore
import Testing
@testable import CrowDaemon

private let interruptTestTmux: String? = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

/// Ctrl-C on a slow link, over the real `/terminal` route and a private tmux
/// server (never the app's, ADR 0012). The page that doesn't ack is the slow
/// link: crowd then holds everything past the first window.
@Suite(.enabled(if: interruptTestTmux != nil), .serialized, .timeLimit(.minutes(2)))
struct TerminalInterruptTests {
    /// Prints 3,000 lines slowly enough that tmux sends every one, hides the
    /// cursor, says so in a file, and waits for Ctrl-C. Then it prints STOPPED.
    private static let script = """
        trap 'printf "STOPPED\\\\n"; exit 0' INT
        i=0
        while [ $i -lt 3000 ]; do
            printf 'L%05d line of a build log, long enough to fill some of the row\\n' $i
            i=$((i+1))
            [ $((i % 20)) -eq 0 ] && sleep 0.01
        done
        printf '\\033[?25l'
        touch "$1"
        while :; do sleep 0.05; done
        """

    private final class Rig: @unchecked Sendable {
        let dir: String
        let controller: TmuxController
        let window: Int

        init(agent: Bool = false) throws {
            dir = NSTemporaryDirectory() + "crow-int-\(UUID().uuidString.prefix(8).lowercased())"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            controller = TmuxController(
                tmuxBinary: interruptTestTmux!, socketPath: dir + "/t.sock",
                sessionName: TerminalCockpit.sessionName)
            try TerminalInterruptTests.script.write(toFile: dir + "/p.sh", atomically: true, encoding: .utf8)
            try controller.newSessionDetached(
                configPath: CrowTerminal.BundledResources.tmuxConfURL?.path, command: "/bin/cat")
            window = try controller.newWindow(command: "/bin/sh")
            try setAgent(agent)
        }

        var printed: Bool { FileManager.default.fileExists(atPath: dir + "/printed") }

        /// What tmux is told the window holds: an agent, or a shell.
        func setAgent(_ agent: Bool) throws {
            _ = try controller.run([
                "set-option", "-w", "-t", "\(TerminalCockpit.sessionName):\(window)",
                "alternate-screen", agent ? "on" : "off",
            ])
        }

        func app(_ makeOutbox: @escaping @Sendable () -> TerminalOutbox = { TerminalOutbox() }) -> some ApplicationProtocol {
            let ws = Router(context: CrowWSContext.self)
            TerminalWebSocket.mount(
                on: ws, cockpit: TerminalCockpit(controller: controller), boundHost: "127.0.0.1",
                sessions: SessionStore(), devRoot: dir, makeOutbox: makeOutbox)
            return Application(
                router: Router(context: CrowHTTPContext.self),
                server: .http1WebSocketUpgrade(
                    webSocketRouter: ws, configuration: .init(ws: CrowDaemon.webSocketConfiguration)),
                configuration: .init(address: .hostname("127.0.0.1", port: 0), serverName: "crowd-test"))
        }

        func tearDown() {
            controller.killServer()
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    /// What the page has received, and how it acks.
    private final class Page: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var _acking = true
        private var _closed = false
        var bytes: Data { lock.withLock { data } }
        var text: String { String(decoding: bytes, as: UTF8.self) }
        var acking: Bool {
            get { lock.withLock { _acking } }
            set { lock.withLock { _acking = newValue } }
        }
        var closed: Bool {
            get { lock.withLock { _closed } }
            set { lock.withLock { _closed = newValue } }
        }
        func receive(_ buffer: ByteBuffer) { lock.withLock { data.append(contentsOf: buffer.readableBytesView) } }

        /// Distinct log lines that arrived.
        var lines: Int {
            Set(text.matches(of: /L(\d{5})/).map { String($0.output.1) }).count
        }
    }

    private static func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<1500 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private static func send(_ out: WebSocketOutboundWriter, _ json: String) async throws {
        try await out.write(.text(json))
    }

    private static func type(_ out: WebSocketOutboundWriter, _ keys: String) async throws {
        try await out.write(.binary(ByteBuffer(string: keys)))
    }

    /// Attach a page to the rig's window, run the script in it until it has
    /// printed everything, and hand over.
    private func withFlood(
        agent: Bool = false, ackDuringFlood: Bool,
        outbox: @escaping @Sendable () -> TerminalOutbox = { TerminalOutbox() },
        _ body: @escaping @Sendable (Rig, Page, WebSocketOutboundWriter) async throws -> Void
    ) async throws {
        let rig = try Rig(agent: agent)
        defer { rig.tearDown() }
        let page = Page()
        try await rig.app(outbox).test(.live) { client in
            try await client.finishConnecting()
            _ = try await client.ws(
                "/terminal?window=\(rig.window)",
                configuration: .init(maxFrameSize: 1 << 24, closeTimeout: .seconds(5))
            ) { inbound, outbound, _ in
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await message in inbound.messages(maxSize: 1 << 24) {
                            guard case .binary(let buffer) = message else { continue }
                            page.receive(buffer)
                            if page.acking {
                                try await Self.send(outbound, #"{"type":"ack","bytes":\#(page.bytes.count)}"#)
                            }
                        }
                        page.closed = true
                    }
                    try await Self.send(outbound, #"{"type":"resize","rows":30,"cols":100}"#)
                    try await Self.send(outbound, #"{"type":"select-window","window":\#(rig.window)}"#)
                    // The replay. After it, crowd knows what kind of window this is.
                    #expect(await Self.until { page.text.contains("\u{1b}[3J") })
                    page.acking = ackDuringFlood
                    try await Self.type(outbound, "/bin/sh \(rig.dir)/p.sh \(rig.dir)/printed\r")
                    #expect(await Self.until { rig.printed })
                    try await body(rig, page, outbound)
                    group.cancelAll()
                }
            }
        }
    }

    @Test func ctrlCInAShellSkipsWhatTheLinkHasNotCarried() async throws {
        try await withFlood(ackDuringFlood: false) { rig, page, out in
            let before = page.lines
            #expect(before < 2500, "crowd must hold some of it back")
            try await Self.type(out, "\u{03}")
            #expect(await Self.until { page.bytes.contains(0x18) })
            page.acking = true
            try await Self.send(out, #"{"type":"ack","bytes":\#(page.bytes.count)}"#)
            #expect(await Self.until { page.text.contains("STOPPED") })
            #expect(page.lines < 2900, "the backlog was dropped, not delivered")

            // The redraw stands alone: it starts from no attributes, the whole
            // scroll region and an absolute cursor, whatever the skip cut out.
            let text = page.text
            let redraw = text[text.index(after: try #require(text.lastIndex(of: "\u{18}")))...]
            #expect(redraw.contains("\u{1b}[1;30r"))
            #expect(redraw.contains("\u{1b}[1;1H"))
            #expect(redraw.contains("L02999"))

            // tmux has every line, and the next replay brings them back.
            let skipped = page.lines
            try await Self.send(out, #"{"type":"select-window","window":\#(rig.window)}"#)
            #expect(await Self.until { page.lines == 3000 })
            #expect(skipped < 3000)
        }
    }

    @Test func aShellThatIsNotInterruptedGetsEveryLine() async throws {
        try await withFlood(ackDuringFlood: false) { _, page, out in
            #expect(page.lines < 2500, "crowd must hold some of it back")
            page.acking = true
            try await Self.send(out, #"{"type":"ack","bytes":\#(page.bytes.count)}"#)
            #expect(await Self.until { page.text.contains("L02999") })
            #expect(page.lines == 3000)
            #expect(!page.bytes.contains(0x18))
        }
    }

    @Test func anAgentGetsEveryLineHoweverSlowAndThroughCtrlC() async throws {
        try await withFlood(agent: true, ackDuringFlood: false) { _, page, out in
            try await Self.type(out, "\u{03}")
            // Without one more ack.
            #expect(await Self.until { page.text.contains("STOPPED") })
            #expect(page.lines == 3000)
            #expect(!page.bytes.contains(0x18))
        }
    }

    /// A link that carries less than a program prints, for as long as it runs.
    /// The page acks, so it is alive, and nobody presses Ctrl-C.
    @Test func aShellFarBehindIsSkippedForward() async throws {
        try await withFlood(ackDuringFlood: false, outbox: { TerminalOutbox(maxBacklog: 64 * 1024) }) { rig, page, out in
            #expect(page.lines < 2500, "crowd must hold some of it back")
            #expect(!page.bytes.contains(0x18))
            page.acking = true
            try await Self.send(out, #"{"type":"ack","bytes":\#(page.bytes.count)}"#)
            #expect(await Self.until { page.bytes.contains(0x18) && page.text.contains("L02999") })
            #expect(page.lines < 2900, "the backlog was dropped, not delivered")
            try await Self.send(out, #"{"type":"select-window","window":\#(rig.window)}"#)
            #expect(await Self.until { page.lines == 3000 })
        }
    }

    /// What may be dropped is settled when it is dropped, not at the last select.
    @Test func aWindowThatBecameAnAgentLosesNothing() async throws {
        try await withFlood(ackDuringFlood: false) { rig, page, out in
            #expect(page.lines < 2500, "crowd must hold some of it back")
            try rig.setAgent(true)
            try await Self.type(out, "\u{03}")
            #expect(await Self.until { page.text.contains("STOPPED") })
            #expect(page.lines == 3000)
            #expect(!page.bytes.contains(0x18))
        }
    }

    /// An agent's output is never dropped, so its page has to connect again.
    @Test func aQueueAtTheHardLimitEndsTheConnection() async throws {
        let rig = try Rig(agent: true)
        defer { rig.tearDown() }
        let page = Page()
        try await rig.app({ TerminalOutbox(hardLimit: 1) }).test(.live) { client in
            try await client.finishConnecting()
            let close = try await client.ws("/terminal?window=\(rig.window)") { inbound, _, _ in
                for try await _ in inbound {} // tmux's first paint is over the limit
                page.closed = true
            }
            #expect(close?.closeCode == .goingAway)
        }
        #expect(page.closed)
        #expect(await Self.until { (try? rig.controller.run(["list-clients"]))?.isEmpty == true })
    }

    /// One socket shows many windows: the answer changes with each select.
    @Test func theKindOfWindowIsReadOnEverySelect() throws {
        let rig = try Rig(agent: true)
        defer { rig.tearDown() }
        let cockpit = TerminalCockpit(controller: rig.controller)
        #expect(!cockpit.selectedPane(group: TerminalCockpit.sessionName, index: rig.window).isShell)
        #expect(cockpit.selectedPane(group: TerminalCockpit.sessionName, index: 0).isShell)
        #expect(!cockpit.selectedPane(group: TerminalCockpit.sessionName, index: 99).isShell)
        cockpit.selectWindow(group: TerminalCockpit.sessionName, index: rig.window)
        #expect(!cockpit.showsShell(group: TerminalCockpit.sessionName))
        cockpit.selectWindow(group: TerminalCockpit.sessionName, index: 0)
        #expect(cockpit.showsShell(group: TerminalCockpit.sessionName))
        #expect(!cockpit.showsShell(group: "no-such-view"))
    }

    @Test func anUnreadableWindowIsNotAShell() {
        #expect(TerminalCockpit.parseSelectedPane("00000 0\n").isShell)
        #expect(!TerminalCockpit.parseSelectedPane("00101 1\n").isShell)
        #expect(!TerminalCockpit.parseSelectedPane("00000\n").isShell)
        #expect(!TerminalCockpit.parseSelectedPane("").isShell)
        #expect(TerminalCockpit.parseSelectedPane("00101 1\n").mouseModes == Data("\u{1b}[?1003h\u{1b}[?1006h".utf8))
        #expect(TerminalCockpit.parseSelectedPane("00000 0\n").mouseModes == nil)
    }
}
