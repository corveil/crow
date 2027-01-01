import CrowTerminal
import Foundation
import Testing
@testable import CrowDaemon

private let repaintTestTmux: String? = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

/// #1678: a `select-window` sent after the client cleared its screen must leave
/// the window painted, even when the view is already on that window.
@Suite struct TerminalCockpitRepaintGateTests {
    @Test func redrawsOnlyWhenTheViewWasAlreadyOnTheWindow() {
        #expect(TerminalCockpit.viewWasAlreadyOn(1, windowIndex: "1\n"))
        #expect(TerminalCockpit.viewWasAlreadyOn(12, windowIndex: " 12 "))
        #expect(!TerminalCockpit.viewWasAlreadyOn(1, windowIndex: "2\n"))
        // A read that says nothing usable is not "already on it": a real switch
        // gets tmux's own redraw, so guessing yes would paint twice.
        #expect(!TerminalCockpit.viewWasAlreadyOn(1, windowIndex: ""))
        #expect(!TerminalCockpit.viewWasAlreadyOn(1, windowIndex: "x"))
    }
}

/// #1678, end to end against a real tmux server on a temp socket (never the
/// app's, ADR 0012). The browser's view is a grouped session with a PTY client
/// attached, as `/terminal` builds it. The panes are idle alt-buffer programs,
/// like Claude Code waiting for input, so crowd's capture-pane replay skips
/// them (CROW-1035) and only tmux's redraw can paint them.
@Suite(.enabled(if: repaintTestTmux != nil), .serialized)
struct TerminalCockpitRepaintTests {
    /// Everything one test owns: the server, the view and its attached client.
    private final class Rig: @unchecked Sendable {
        let dir: String
        let controller: TmuxController
        let cockpit: TerminalCockpit
        let pty = PTYProcess(deliverOnMainQueue: false)
        private(set) var group = ""
        private let lock = NSLock()
        private var bytes = Data()

        init() throws {
            let id = UUID().uuidString.prefix(8).lowercased()
            dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("crow-1678-\(id)")
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            controller = TmuxController(
                tmuxBinary: repaintTestTmux!,
                socketPath: (dir as NSString).appendingPathComponent("t.sock"),
                sessionName: TerminalCockpit.sessionName)
            cockpit = TerminalCockpit(controller: controller)
        }

        /// A pane that switches to the alt buffer, paints `marker` once and
        /// idles. Every SIGWINCH it gets appends a line to `winch-<marker>`.
        func altPaneCommand(marker: String) throws -> String {
            let script = (dir as NSString).appendingPathComponent("pane.sh")
            if !FileManager.default.fileExists(atPath: script) {
                try """
                trap 'echo w >> "$2"' WINCH
                printf '\\033[?1049h\\033[H\\033[2J%s' "$1"
                while :; do sleep 0.1; done
                """.write(toFile: script, atomically: true, encoding: .utf8)
            }
            return "/bin/sh '\(script)' '\(marker)' '\(winchLog(marker))'"
        }

        func winchLog(_ marker: String) -> String {
            (dir as NSString).appendingPathComponent("winch-\(marker)")
        }

        func winchCount(_ marker: String) -> Int {
            ((try? String(contentsOfFile: winchLog(marker), encoding: .utf8)) ?? "")
                .split(separator: "\n").count
        }

        /// Open a grouped view and attach a PTY client to it the way `/terminal`
        /// does: select `window` first and start the PTY at its size.
        func attach(window: Int) throws {
            group = cockpit.openViewSession()
            let size = cockpit.attachSize(group: group, window: window)
            pty.onOutput = { [weak self] data in
                guard let self else { return }
                lock.lock(); bytes.append(data); lock.unlock()
            }
            try pty.start(
                command: cockpit.attachCommand(group: group),
                workingDirectory: nil,
                initialSize: size)
        }

        /// What the client was sent since the last `clearOutput`, which stands
        /// in for the browser's `clearTermBuffer`.
        func output() -> String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: bytes, as: UTF8.self)
        }

        func clearOutput() {
            lock.lock(); bytes.removeAll(); lock.unlock()
        }

        func tearDown() {
            pty.terminate()
            controller.killServer()
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    private static func waitUntil(
        _ seconds: Double, _ condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    /// Two idle alt-buffer agents at windows 1 and 2, the view attached on 1.
    private static func makeRig() async throws -> Rig {
        let rig = try Rig()
        try rig.controller.newSessionDetached(
            configPath: "/dev/null", command: "/bin/sh -c 'while :; do sleep 1; done'")
        let one = try rig.controller.newWindow(command: try rig.altPaneCommand(marker: "AGENT-ONE"))
        let two = try rig.controller.newWindow(command: try rig.altPaneCommand(marker: "AGENT-TWO"))
        #expect(one == 1 && two == 2)
        let inAltBuffer = await waitUntil(5) {
            [1, 2].allSatisfy { index in
                (try? rig.controller.displayMessage(
                    target: "\(TerminalCockpit.sessionName):\(index)", format: "#{alternate_on}"))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            }
        }
        #expect(inAltBuffer, "both panes are in the alt buffer, so crowd sends them no replay")
        try rig.attach(window: 1)
        #expect(
            await waitUntil(5) { rig.output().contains("AGENT-ONE") },
            "the attach paints the window it lands on")
        return rig
    }

    /// The reported bug: terminal Manager → SDK session → the same Manager. The
    /// SDK session cleared the screen without moving the socket, and the select
    /// coming back names the window the view is still on.
    @Test func reselectingTheCurrentWindowWithRepaintRedrawsIt() async throws {
        let rig = try await Self.makeRig()
        defer { rig.tearDown() }

        // The cause: tmux draws nothing for a select of the current window.
        rig.clearOutput()
        #expect(rig.cockpit.selectWindow(group: rig.group, index: 1) == false)
        try await Task.sleep(nanoseconds: 750_000_000)
        #expect(!rig.output().contains("AGENT-ONE"), "a plain re-select paints nothing")

        // Settle any SIGWINCH from the attach before counting.
        try await Task.sleep(nanoseconds: 300_000_000)
        let winchBefore = rig.winchCount("AGENT-ONE")

        rig.clearOutput()
        #expect(rig.cockpit.selectWindow(group: rig.group, index: 1, repaint: true) == true)
        #expect(
            await Self.waitUntil(5) { rig.output().contains("AGENT-ONE") },
            "with repaint, the window the view is already on is drawn again")

        // refresh-client resizes nothing: the agent gets no SIGWINCH (#637).
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(rig.winchCount("AGENT-ONE") == winchBefore, "the redraw must not SIGWINCH the agent")
    }

    /// Terminal → terminal stays as it was: a real switch is tmux's own redraw,
    /// with no second one from crowd.
    @Test func switchingWindowsWithRepaintLeavesTheRedrawToTmux() async throws {
        let rig = try await Self.makeRig()
        defer { rig.tearDown() }

        rig.clearOutput()
        #expect(
            rig.cockpit.selectWindow(group: rig.group, index: 2, repaint: true) == false,
            "the window changed, so crowd asks for no extra redraw")
        #expect(
            await Self.waitUntil(5) { rig.output().contains("AGENT-TWO") },
            "tmux paints the window it switched to")
    }

    /// A select that fails (the window is gone) redraws nothing.
    @Test func aFailedSelectAsksForNoRedraw() async throws {
        let rig = try await Self.makeRig()
        defer { rig.tearDown() }

        #expect(rig.cockpit.selectWindow(group: rig.group, index: 9, repaint: true) == false)
    }

    /// `lines` cuts the history off at the newest ones and keeps the whole
    /// screen; without it the replay holds every line.
    @Test func replaysOnlyTheNewestLinesWhenAsked() async throws {
        let rig = try Rig()
        defer { rig.tearDown() }
        try rig.controller.newSessionDetached(
            configPath: "/dev/null",
            command: "/bin/sh -c 'seq -f row-%g 1 500; echo ALL-PRINTED; while :; do sleep 1; done'")
        let session = TerminalCockpit.sessionName
        let printed = await Self.waitUntil(5) {
            (try? rig.controller.capturePane(target: "\(session):0"))?.contains("ALL-PRINTED") == true
        }
        #expect(printed)
        let screen = try #require(rig.cockpit.windowSize(group: session)).rows

        func rows(_ lines: Int?) -> [String] {
            let frame = rig.cockpit.replayData(group: session, index: 0, lines: lines) ?? Data()
            return String(decoding: frame, as: UTF8.self)
                .components(separatedBy: "\r\n").filter { $0.contains("row-") }
        }
        let all = rows(nil)
        #expect(all.count == 500)
        #expect(all.first?.hasSuffix("row-1") == true)
        // The screen holds the newest rows, ALL-PRINTED and the cursor's line.
        let short = rows(100)
        #expect(short.count == 100 + screen - 2)
        #expect(short.last == "row-500")
    }
}
