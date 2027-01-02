import CrowCore
import Foundation

/// Reads Tailscale through its command line (ADR 0055). It only ever reads:
/// the two commands below change nothing in Tailscale.
public struct TailscaleCLI: Sendable {
    public enum Failure: Error, Sendable, Equatable {
        case notInstalled
        /// In crowd's own words. Never what `tailscale` printed, which can
        /// hold a sign-in link or a key.
        case failed(String)
    }

    /// `tailscale status --json`.
    public var status: @Sendable () async -> Result<Data, Failure>
    /// `tailscale serve status --json`: what this machine serves.
    public var serveStatus: @Sendable () async -> Result<Data, Failure>

    public init(
        status: @escaping @Sendable () async -> Result<Data, Failure>,
        serveStatus: @escaping @Sendable () async -> Result<Data, Failure>
    ) {
        self.status = status
        self.serveStatus = serveStatus
    }

    /// The installed `tailscale`, each run stopped after `limit`.
    public static func live(
        limit: Duration = .seconds(5), find: @escaping @Sendable () -> String? = { installed() }
    ) -> TailscaleCLI {
        TailscaleCLI(
            status: { await run(["status", "--json"], limit: limit, find: find) },
            serveStatus: { await run(["serve", "status", "--json"], limit: limit, find: find) })
    }

    /// On `PATH`, else inside the Mac app, which puts a command on `PATH` only
    /// when asked to.
    public static func installed() -> String? {
        if let found = ShellEnvironment.shared.findExecutable("tailscale") { return found }
        #if os(macOS)
        let app = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        if FileManager.default.isExecutableFile(atPath: app) { return app }
        #endif
        return nil
    }

    private static func run(
        _ arguments: [String], limit: Duration, find: @Sendable () -> String?
    ) async -> Result<Data, Failure> {
        guard let binary = find() else { return .failure(.notInstalled) }
        let name = "tailscale " + arguments.filter { !$0.hasPrefix("-") }.joined(separator: " ")
        let work = Task {
            // Without this the Mac app's own binary could open its window.
            await StartWorkProcess.run(
                [binary] + arguments, env: ["TAILSCALE_BE_CLI": "1"], cwd: nil, killOnCancel: true)
        }
        // Whichever comes first answers, so a command that ignores being
        // stopped can't hold crowd up.
        let once = Once()
        return await withCheckedContinuation { done in
            let timer = Task {
                try await Task.sleep(for: limit)
                work.cancel()
                if once.claim() { done.resume(returning: .failure(.failed("\(name) didn't answer in time"))) }
            }
            Task {
                let result = await work.value
                timer.cancel()
                guard once.claim() else { return }
                done.resume(returning: result.exitCode == 0
                    ? .success(Data(result.stdout.utf8))
                    : .failure(.failed("\(name) failed (exit code \(result.exitCode))")))
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.withLock {
                defer { claimed = true }
                return !claimed
            }
        }
    }
}
