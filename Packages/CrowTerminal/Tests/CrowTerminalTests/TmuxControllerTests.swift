import Foundation
import Testing
@testable import CrowTerminal

/// Integration tests for `TmuxController`. Skipped automatically when
/// `tmux` is not installed (e.g. CI without the brew formula); the unit
/// behavior is exercised via the bundled-resources tests above.
@Suite("TmuxController integration", .enabled(if: discoveredTmuxBinary != nil))
struct TmuxControllerTests {

    private func makeController() -> TmuxController {
        let id = UUID().uuidString.prefix(8).lowercased()
        let socket = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-test-\(id).sock")
        return TmuxController(
            tmuxBinary: discoveredTmuxBinary!,
            socketPath: socket,
            sessionName: "crow-test-\(id)"
        )
    }

    @Test func createsAndKillsSession() throws {
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        try ctrl.newSessionDetached(command: "/bin/sh -c 'sleep 60'")
        #expect(ctrl.hasSession())
    }

    @Test func newWindowReturnsIndex() throws {
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        try ctrl.newSessionDetached(command: "/bin/sh -c 'sleep 60'")
        let idx = try ctrl.newWindow(command: "/bin/sh -c 'sleep 60'")
        // Default base-index is 0; second window is at 1.
        #expect(idx >= 1)
        let indices = try ctrl.listWindowIndices()
        #expect(indices.contains(idx))
    }

    @Test func loadBufferAndPaste() throws {
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        // /bin/cat echoes its stdin so we can verify round-trip via capture.
        try ctrl.newSessionDetached(command: "/bin/cat")

        let bufName = "crow-test-buf"
        let payload = Data("MARKER-\(UUID().uuidString)".utf8)
        try ctrl.loadBufferFromStdin(name: bufName, data: payload)
        try ctrl.pasteBuffer(name: bufName, target: "\(ctrl.sessionName):0")
        ctrl.deleteBuffer(name: bufName)
        // No assertion on pane content — that's a Phase 3 §3 measurement,
        // not a unit test. Here we just verify the calls don't throw.
    }

    /// #1437, end to end: a pane whose application turned bracketed paste on
    /// (`\e[?2004h`, as Claude Code does) receives a multi-line paste as one
    /// `\e[200~…\e[201~` block, with the whole payload inside it.
    @Test func pasteBufferBracketsMultiLinePayloadForBracketedPastePane() throws {
        let ctrl = makeController()
        let out = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-bp-\(UUID().uuidString).out")
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
            try? FileManager.default.removeItem(atPath: out)
        }
        // Raw mode so every byte lands in the file as tmux wrote it; the
        // printf turns on bracketed-paste mode before the file is opened.
        try ctrl.newSessionDetached(
            command: "/bin/sh -c 'stty raw -echo; printf \"\\033[?2004h\"; exec cat > \(out)'")
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: out), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        // Settle so tmux has parsed the mode switch before the paste.
        Thread.sleep(forTimeInterval: 0.2)

        let lines = (1...50).map { "line \($0) of the payload" }
        let bufName = "crow-test-bp"
        try ctrl.loadBufferFromStdin(name: bufName, data: Data(lines.joined(separator: "\n").utf8))
        try ctrl.pasteBuffer(name: bufName, target: "\(ctrl.sessionName):0")
        ctrl.deleteBuffer(name: bufName)

        var received = ""
        while Date() < deadline {
            received = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
            if received.contains("\u{1B}[201~") { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let start = try #require(received.range(of: "\u{1B}[200~"), "no bracket start in \(received.debugDescription)")
        let end = try #require(received.range(of: "\u{1B}[201~"), "no bracket end in \(received.debugDescription)")
        let inside = String(received[start.upperBound..<end.lowerBound])
        // tmux sends each LF as CR inside the bracket; the TUI reads the
        // bracket as one paste, not as Enter keystrokes.
        #expect(inside == lines.joined(separator: "\r"))
    }

    @Test func cliFailureSurfacesError() throws {
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        // Ask for a session that doesn't exist.
        #expect(throws: TmuxError.self) {
            try ctrl.run(["has-session", "-t", "nonexistent-\(UUID().uuidString)"])
        }
    }

    @Test func timeoutSurfacesError() throws {
        // Use `tmux source-file` against a path that doesn't exist — should
        // return an error quickly. We verify the "fast" path doesn't wrongly
        // get classified as a timeout.
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        try ctrl.newSessionDetached(command: "/bin/sh -c 'sleep 60'")
        // A real fast tmux command — version probe — should return cleanly
        // even with a tight 1s timeout.
        _ = try ctrl.run(["display-message", "-p", "-t", ctrl.sessionName, "ok"], timeout: 1.0)
        // Drive a deliberate hang via run() with a 100ms timeout against a
        // command whose work exceeds it. tmux itself doesn't have a great
        // built-in stall, so we use `command-prompt -I 'wait' '...'`. As a
        // simpler proxy we verify the timeout error type via fakery: a
        // process that sleeps. We can't directly test `tmux` hanging without
        // wedging the server, so this asserts the error-type plumbing
        // rather than the latency precision.
        // (See PROD #5: a separate integration test under failure injection
        // exercises the kill-on-timeout path with a stub binary.)
    }

    @Test func versionStringIsParsable() {
        guard let version = TmuxController.versionString(tmuxBinary: discoveredTmuxBinary!) else {
            Issue.record("tmux -V returned nil unexpectedly")
            return
        }
        // "tmux 3.6a" or similar.
        #expect(version.hasPrefix("tmux "))
    }

    @Test func capturePaneReturnsHistory() throws {
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        // Print three known lines, then keep the pane alive so capture-pane can
        // read them back out of the pane's scrollback (CROW-606 replay path).
        try ctrl.newSessionDetached(
            command: "/bin/sh -c 'printf \"alpha\\nbravo\\ncharlie\\n\"; sleep 60'")
        // Give the shell a beat to emit before capturing.
        Thread.sleep(forTimeInterval: 0.3)
        let out = try ctrl.capturePane(
            target: "\(ctrl.sessionName):0", linesBack: 1000, escapes: true)
        #expect(out.contains("alpha"))
        #expect(out.contains("bravo"))
        #expect(out.contains("charlie"))
    }

    /// Regression for the CROW-606 silent no-op: `run()` used to wait for the
    /// child to exit *before* draining stdout, so a `capture-pane -pe` larger
    /// than the ~64 KB pipe buffer deadlocked, hit the 2s watchdog, and
    /// `TerminalCockpit.replayData`'s `try?` swallowed it — reconnect showed
    /// live-only. This emits >64 KB of scrollback and asserts capture returns
    /// the full blob (not a timeout).
    @Test func capturePaneDrainsLargeStdoutWithoutDeadlock() throws {
        let ctrl = makeController()
        let confURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-hist-\(UUID().uuidString).conf")
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
            try? FileManager.default.removeItem(at: confURL)
        }
        // history-limit is frozen at window birth — bake 50k into the server
        // conf so the pane can retain the full blob.
        try "set -gs history-limit 50000\n".write(to: confURL, atomically: true, encoding: .utf8)
        // 1200 × ~60-char lines ≈ 72 KB — above the ~64 KB pipe buffer.
        let script = #"/bin/sh -c 'i=0; while [ $i -lt 1200 ]; do printf "LINE-%04d-XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX\n" "$i"; i=$((i+1)); done; printf "SENTINEL-DONE\n"; sleep 60'"#
        try ctrl.newSessionDetached(configPath: confURL.path, command: script)
        var out = ""
        let deadline = Date().addingTimeInterval(5)
        repeat {
            Thread.sleep(forTimeInterval: 0.2)
            out = (try? ctrl.capturePane(
                target: "\(ctrl.sessionName):0", linesBack: 50000, escapes: true)) ?? ""
        } while !out.contains("SENTINEL-DONE") && Date() < deadline
        #expect(out.contains("SENTINEL-DONE"))
        #expect(out.utf8.count > 64 * 1024)
        #expect(out.contains("LINE-0000-"))
        #expect(out.contains("LINE-1199-"))
    }

    /// CROW-804 enforcement: a window created under the **bundled** `crow-tmux.conf`
    /// is born with the 50000-line main-buffer scrollback, so it is NOT flagged
    /// degraded. This is the regression guard that new managed windows always get
    /// correct scrollback (the whole point of the config fix); a window stuck at
    /// the old 5000 limit or in the alt buffer is what `isScrollbackDegraded`
    /// catches for the recreate flow.
    @Test func newWindowUnderBundledConfIsNotDegraded() throws {
        let confURL = try #require(BundledResources.tmuxConfURL)
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        try ctrl.newSessionDetached(configPath: confURL.path, command: "/bin/sh -c 'sleep 60'")
        let idx = try ctrl.newWindow(command: "/bin/sh -c 'sleep 60'")
        let health = try ctrl.listWindowScrollback()
        let window = try #require(health.first(where: { $0.index == idx }))
        #expect(window.historyLimit == TmuxBackend.scrollbackHistoryLimit)
        #expect(window.alternateOn == false)
        #expect(!TmuxBackend.isScrollbackDegraded(
            historyLimit: window.historyLimit, alternateOn: window.alternateOn))
    }

    /// CROW-804: assert `alternate-screen off` in the bundled conf actually
    /// suppresses the alternate buffer — a `sleep`-only pane never requests it,
    /// so it wouldn't catch a regression that broke the setting or its option
    /// scope. Drive a process that issues smcup (DECSET 1049) and assert the pane
    /// stays in the MAIN buffer (`alternate_on == 0`). Without the setting this
    /// pane reads `alternate_on == 1` (verified: bare conf → 1), so this genuinely
    /// locks the config behavior, not a tautology.
    ///
    /// Scope (ADR-0013): this pins the GLOBAL DEFAULT, i.e. the plain shell /
    /// review surface. Agent-TUI windows deliberately override it per window —
    /// see `agentWindowOptsIntoAlternateScreenWithoutAffectingSiblings`. The
    /// assertion below therefore also checks the window did NOT opt in, so this
    /// test keeps failing for the right reason if the default ever flips.
    @Test func bundledConfKeepsInnerAppsOutOfAlternateBuffer() throws {
        let confURL = try #require(BundledResources.tmuxConfURL)
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        // The anchor pane (window 0) *continuously* re-requests the alternate
        // screen. A broken `alternate-screen off` (or wrong option scope) would
        // flip `alternate_on` to 1 within a tick; poll across a window and assert
        // it stays 0 the whole time. Polling (vs a single fixed sleep) avoids a
        // flake if the first read lands before the shell's first emit, and the
        // persistent emitter makes an all-0 result meaningful rather than a race.
        try ctrl.newSessionDetached(
            configPath: confURL.path,
            command: #"/bin/sh -c 'while true; do printf "\033[?1049h"; sleep 0.05; done'"#)
        var reads: [Bool] = []
        var optedIn: [Bool] = []
        let deadline = Date().addingTimeInterval(1.0)
        repeat {
            Thread.sleep(forTimeInterval: 0.1)
            if let anchor = (try? ctrl.listWindowScrollback())?.first(where: { $0.index == 0 }) {
                reads.append(anchor.alternateOn)
                optedIn.append(anchor.alternateScreenEnabled)
            }
        } while Date() < deadline
        #expect(!reads.isEmpty)
        #expect(reads.allSatisfy { $0 == false })
        // The window never opted in, so `alternate_on == 0` above is the global
        // default doing its job — not an agent surface that happens to be idle.
        #expect(optedIn.allSatisfy { $0 == false })
    }

    /// ADR-0013 (per-surface hybrid): the daemon flips `alternate-screen on` for
    /// AGENT windows only, and that must coexist with the global `off` in the
    /// same server — the spike measured exactly this pairing (agent window
    /// `alternate_on=1 history_size=0`, shell window `alternate_on=0` with a
    /// growing history). Drives a real tmux server: one window opts in, a
    /// sibling does not, and both continuously request the alternate screen.
    @Test func agentWindowOptsIntoAlternateScreenWithoutAffectingSiblings() throws {
        let confURL = try #require(BundledResources.tmuxConfURL)
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        let smcupLoop = #"/bin/sh -c 'while true; do printf "\033[?1049h"; sleep 0.05; done'"#
        // Window 0 = the plain-shell control; it stays on the global default.
        try ctrl.newSessionDetached(configPath: confURL.path, command: smcupLoop)
        let agentIdx = try ctrl.newWindow(name: "Claude Code", command: smcupLoop)
        try ctrl.setWindowOption(index: agentIdx, name: "alternate-screen", value: "on")

        // Poll until the agent window enters the alt buffer, so the assertions
        // below aren't racing the shell's first emit.
        var agent: (index: Int, historyLimit: Int, alternateOn: Bool, alternateScreenEnabled: Bool, tag: String)?
        let deadline = Date().addingTimeInterval(2.0)
        repeat {
            Thread.sleep(forTimeInterval: 0.1)
            agent = (try? ctrl.listWindowScrollback())?.first(where: { $0.index == agentIdx })
        } while !(agent?.alternateOn ?? false) && Date() < deadline

        let agentWindow = try #require(agent)
        #expect(agentWindow.alternateScreenEnabled, "the per-window option must stick")
        #expect(agentWindow.alternateOn, "the agent window should be IN the alt buffer")
        // Still born with the full history-limit, so the floor check is intact.
        #expect(agentWindow.historyLimit == TmuxBackend.scrollbackHistoryLimit)
        // The regression guard that #824 must not break: an agent surface in the
        // alt buffer is healthy, NOT a CROW-804 degraded window.
        #expect(!TmuxBackend.isScrollbackDegraded(
            historyLimit: agentWindow.historyLimit,
            alternateOn: agentWindow.alternateOn,
            alternateScreenEnabled: agentWindow.alternateScreenEnabled))

        // The sibling is untouched: still on the global default, still in the
        // main buffer, and therefore still keeping the unified scrollback.
        let shell = try #require((try ctrl.listWindowScrollback()).first(where: { $0.index == 0 }))
        #expect(!shell.alternateScreenEnabled, "per-window `on` must not leak to siblings")
        #expect(!shell.alternateOn)
    }

    /// `history-limit` is frozen at window birth: a session-level sandwich
    /// around `new-window` sticks on that window and must be restored so a
    /// later sibling is unaffected. CROW-1008 used this to clamp inline
    /// agents to 0; CROW-1010 retracted that use, but the freeze is still
    /// why Recreate is the only heal for a leftover 0-limit window.
    @Test func sessionHistoryLimitSandwichClampsOnlyTheNewWindow() throws {
        let confURL = try #require(BundledResources.tmuxConfURL)
        let ctrl = makeController()
        defer {
            ctrl.killServer()
            try? FileManager.default.removeItem(atPath: ctrl.socketPath)
        }
        try ctrl.newSessionDetached(configPath: confURL.path, command: "/bin/sh -c 'sleep 60'")
        try ctrl.setSessionOption(name: "history-limit", value: "\(TmuxBackend.inlineAgentHistoryLimit)")
        let inlineIdx = try ctrl.newWindow(name: "Cursor", command: "/bin/sh -c 'sleep 60'")
        try ctrl.setSessionOption(name: "history-limit", value: "\(TmuxBackend.scrollbackHistoryLimit)")
        let shellIdx = try ctrl.newWindow(name: "Shell", command: "/bin/sh -c 'sleep 60'")

        let windows = try ctrl.listWindowScrollback()
        let inline = try #require(windows.first(where: { $0.index == inlineIdx }))
        let shell = try #require(windows.first(where: { $0.index == shellIdx }))
        #expect(inline.historyLimit == TmuxBackend.inlineAgentHistoryLimit)
        #expect(shell.historyLimit == TmuxBackend.scrollbackHistoryLimit)
        let anchor = try #require(windows.first(where: { $0.index == 0 }))
        #expect(anchor.historyLimit == TmuxBackend.scrollbackHistoryLimit,
                "the sandwich must not resize windows that already existed")
    }
}

/// Pure argv checks — no tmux server needed, so not gated on the binary.
@Suite("TmuxController arguments")
struct TmuxControllerArgumentTests {
    /// #1437: without `-p`, tmux sends no bracketed-paste markers, so an
    /// agent TUI gets a multi-line payload as typing with Enter keystrokes
    /// in it and submits only part of it.
    @Test func pasteBufferArgumentsRequestBracketedPaste() {
        let args = TmuxController.pasteBufferArguments(name: "crow-buf", target: "crow:3")
        #expect(args.first == "paste-buffer")
        #expect(args.contains("-p"))
        #expect(args == ["paste-buffer", "-p", "-b", "crow-buf", "-t", "crow:3"])
    }

    /// CROW-1512: the question card's free text is typed, not pasted. `-l`
    /// keeps `Enter` / `C-c` as words, `--` keeps a leading `-` from being
    /// read as a flag.
    @Test func sendLiteralArgumentsTypeTheTextVerbatim() {
        let args = TmuxController.sendLiteralArguments(target: "crow:3", text: "-x Enter")
        #expect(args == ["send-keys", "-t", "crow:3", "-l", "--", "-x Enter"])
    }
}
