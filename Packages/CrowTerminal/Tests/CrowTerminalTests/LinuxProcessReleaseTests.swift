#if os(Linux)
import Foundation
import Testing
@testable import CrowTerminal

/// Foundation on Linux frees a finished `Process` only in `waitUntilExit()`,
/// and reports an exit only once everything the command started is gone.
/// `TmuxController` has to let go of its commands and stop waiting in spite of
/// that. A shell script stands in for tmux, so these need no tmux, and PR CI
/// runs them (`ci.yml` names this suite).
@Suite("Linux process release", .serialized)
struct LinuxProcessReleaseTests {
    enum Call: String, CaseIterable {
        case run, runStopped, loadBuffer, loadBufferStopped, version, versionStopped

        var script: String { rawValue.hasSuffix("Stopped") ? "exec sleep 300" : "exit 0" }

        func make(with tmux: FakeTmux) {
            let controller = tmux.controller
            switch self {
            case .run: _ = try? controller.run(["x"])
            case .runStopped: _ = try? controller.run(["x"], timeout: 0.2)
            case .loadBuffer: try? controller.loadBufferFromStdin(name: "b", data: Data("x".utf8))
            case .loadBufferStopped: try? controller.loadBufferFromStdin(name: "b", data: Data("x".utf8), timeout: 0.2)
            case .version, .versionStopped: _ = TmuxController.versionString(tmuxBinary: controller.tmuxBinary)
            }
        }
    }

    @Test(arguments: Call.allCases)
    func noPipeStaysOpenAfterTheCommand(call: Call) async throws {
        let tmux = try FakeTmux(call.script)
        defer { tmux.remove() }
        // The command may share a pipe this process already had, as its stdin.
        let before = Set(openFiles())
        call.make(with: tmux)
        let pipes = try tmux.pipes().subtracting(before)
        try #require(pipes.count == 2)
        #expect(await eventually { pipes.isDisjoint(with: openFiles()) })
    }

    /// `new-session` has no pipe to recognise, so count its `/dev/null`. Ten
    /// runs leave ten open without the fix; another test may hold a few.
    @Test func newSessionLeavesNoDevNullOpen() async throws {
        let tmux = try FakeTmux("exit 0")
        defer { tmux.remove() }
        func devNulls() -> Int { openFiles().filter { $0 == "/dev/null" }.count }
        let before = devNulls()
        for _ in 0..<10 { try tmux.controller.newSessionDetached() }
        #expect(await eventually { devNulls() < before + 5 })
    }

    /// What starting a real tmux server looks like: the command ends, and what
    /// it left running keeps Foundation from reporting that.
    @Test func theWaitEndsWhileSomethingTheCommandStartedLivesOn() async throws {
        let tmux = try FakeTmux("sleep 30 >/dev/null 2>&1 & echo $! > \"$0.child\"")
        defer { tmux.remove() }
        let before = Set(openFiles())
        let started = Date()
        #expect(throws: TmuxError.self) { try tmux.controller.run(["x"], timeout: 0.2) }
        #expect(Date().timeIntervalSince(started) < 15)

        // The exit is reported when the child is gone, and lets go then.
        kill(try #require(tmux.child()), SIGKILL)
        let pipes = try tmux.pipes().subtracting(before)
        try #require(pipes.count == 2)
        #expect(await eventually { pipes.isDisjoint(with: openFiles()) })
    }

    /// A script that writes down which pipes it was given, then runs `body`.
    struct FakeTmux {
        private let folder: URL
        private var path: String { folder.appendingPathComponent("tmux").path }
        var controller: TmuxController {
            TmuxController(tmuxBinary: path, socketPath: "unused", sessionName: "unused")
        }

        init(_ body: String) throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("crow-release-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try """
                #!/bin/sh
                files=$(readlink /proc/$$/fd/0 /proc/$$/fd/1 /proc/$$/fd/2)
                echo "$files" > "$0.files"
                \(body)
                """.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        }

        func pipes() throws -> Set<String> {
            Set(try String(contentsOfFile: path + ".files", encoding: .utf8)
                .split(separator: "\n").map(String.init).filter { $0.hasPrefix("pipe:") })
        }

        func child() -> pid_t? {
            (try? String(contentsOfFile: path + ".child", encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }

    private func openFiles() -> [String] {
        let folder = "/proc/self/fd/"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .compactMap { try? FileManager.default.destinationOfSymbolicLink(atPath: folder + $0) }
    }

    /// Foundation lets go on a thread of its own, so give it up to 5 s.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
#endif
