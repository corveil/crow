import Foundation
import Testing
@testable import CrowTerminal

/// `paneCurrentCommands()` runs tmux on the main actor, so it must not run it
/// when no terminal is bound: the answer is empty either way. A fake tmux
/// that logs each run stands in for the real one.
@Suite("Pane command reads")
@MainActor
struct PaneCommandReadTests {
    private struct Rig {
        let backend: TmuxBackend
        let log: String
        var runs: Int {
            (try? String(contentsOfFile: log, encoding: .utf8))?.split(separator: "\n").count ?? 0
        }
    }

    /// A backend whose tmux logs a line per run, then does `body`.
    private static func rig(_ body: String) throws -> Rig {
        let dir = NSTemporaryDirectory() + "crow-fake-tmux-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let script = dir + "/fake-tmux", log = dir + "/runs"
        try "#!/bin/sh\necho run >> '\(log)'\n\(body)\n".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let backend = TmuxBackend()
        backend.configure(tmuxBinary: script, socketPath: dir + "/none.sock")
        backend.controller = TmuxController(
            tmuxBinary: script, socketPath: dir + "/none.sock", sessionName: TmuxBackend.cockpitSessionName)
        return Rig(backend: backend, log: log)
    }

    @Test func noBoundTerminalRunsNoTmux() throws {
        let rig = try Self.rig("printf '1\\t@1\\t\\tclaude\\n'")
        #expect(rig.backend.paneCurrentCommands() == [:])
        #expect(rig.backend.paneCurrentCommand(id: UUID()) == nil)
        #expect(rig.runs == 0)
    }

    /// The case that froze crowd for the 2 s watchdog on every read.
    @Test func noBoundTerminalIsNotHeldByAHungTmux() throws {
        let rig = try Self.rig("exec sleep 60")
        var timeouts = 0
        rig.backend.onUnresponsive = { _ in timeouts += 1 }
        #expect(rig.backend.paneCurrentCommands() == [:])
        #expect(rig.runs == 0)
        #expect(timeouts == 0)
    }

    /// Nil means "tmux isn't running", which callers keep apart from "no pane
    /// runs anything".
    @Test func noControllerIsStillNil() {
        #expect(TmuxBackend().paneCurrentCommands() == nil)
    }

    @Test func boundTerminalsAreReadFreshEachTime() throws {
        let a = UUID(), b = UUID()
        let rig = try Self.rig("printf '1\\t@1\\t\(a.uuidString)\\tclaude\\n5\\t@2\\t\(b.uuidString)\\tzsh\\n'")
        rig.backend.bindings = [a: TmuxWindowRef(windowID: "@1", index: 1), b: TmuxWindowRef(windowID: "@2", index: 2)]
        #expect(rig.backend.paneCurrentCommands() == [a: "claude", b: "zsh"])
        #expect(rig.backend.paneCurrentCommands() == [a: "claude", b: "zsh"])
        #expect(rig.runs == 2, "one tmux run a read, never a reused answer")
        #expect(rig.backend.bindings[b]?.index == 5, "the window's index is refreshed")
    }

    /// Dropping the last stale binding makes the next read free.
    @Test func aStaleBindingIsDroppedThenNothingIsAsked() throws {
        let id = UUID()
        let rig = try Self.rig("printf '1\\t@9\\t\\tzsh\\n'")
        rig.backend.bindings = [id: TmuxWindowRef(windowID: "@1", index: 1)]
        #expect(rig.backend.paneCurrentCommands() == [:])
        #expect(!rig.backend.isRegistered(id: id))
        #expect(rig.runs == 1)
        #expect(rig.backend.paneCurrentCommands() == [:])
        #expect(rig.runs == 1)
    }

    @Test func aFailedReadWithABoundTerminalIsNilAndKeepsTheBinding() throws {
        let id = UUID()
        let rig = try Self.rig("exit 1")
        rig.backend.bindings = [id: TmuxWindowRef(windowID: "@1", index: 1)]
        #expect(rig.backend.paneCurrentCommands() == nil)
        #expect(rig.backend.isRegistered(id: id))
        #expect(rig.runs == 1)
    }

    @Test func aHungTmuxWithABoundTerminalTimesOutAndIsReported() throws {
        let id = UUID()
        let rig = try Self.rig("exec sleep 60")
        var timeouts = 0
        rig.backend.onUnresponsive = { _ in timeouts += 1 }
        rig.backend.bindings = [id: TmuxWindowRef(windowID: "@1", index: 1)]
        #expect(rig.backend.paneCurrentCommands() == nil)
        #expect(timeouts == 1)
        #expect(rig.backend.isRegistered(id: id))
    }
}
