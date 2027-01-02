import CrowCore
import Foundation

/// Tailscale through its command line: two reads (ADR 0055), and the one route
/// Crow sets up when its Tailscale switch is on (ADR 0056). `tailscale funnel`,
/// which would open Crow to the internet, is never run.
public struct TailscaleCLI: Sendable {
    public enum Failure: Error, Sendable, Equatable {
        case notInstalled
        /// In crowd's own words. Never what `tailscale` printed, which can
        /// hold a sign-in link or a key.
        case failed(String)
    }

    /// How a command that changes something ended.
    public enum Change: Sendable, Equatable {
        case done
        case notInstalled
        /// Tailscale takes changes only from root or its operator. Linux.
        case notPermitted
        /// In crowd's own words, like ``Failure/failed(_:)``. It may still
        /// have taken effect.
        case failed(String)
    }

    /// `tailscale status --json`.
    public var status: @Sendable () async -> Result<Data, Failure>
    /// `tailscale serve status --json`: what this machine serves.
    public var serveStatus: @Sendable () async -> Result<Data, Failure>
    /// Open `target` (`http://127.0.0.1:8787`) at the root of an HTTPS port,
    /// on the tailnet only, until it is turned off. It replaces what the root
    /// opened and ends Funnel on that port, so the caller checks both first.
    public var serveOn: @Sendable (_ httpsPort: Int, _ target: String) async -> Change
    /// Take the root of an HTTPS port away. Its other paths stay.
    public var serveOff: @Sendable (_ httpsPort: Int) async -> Change

    public init(
        status: @escaping @Sendable () async -> Result<Data, Failure>,
        serveStatus: @escaping @Sendable () async -> Result<Data, Failure>,
        serveOn: @escaping @Sendable (Int, String) async -> Change = { _, _ in .failed("read only") },
        serveOff: @escaping @Sendable (Int) async -> Change = { _ in .failed("read only") }
    ) {
        self.status = status
        self.serveStatus = serveStatus
        self.serveOn = serveOn
        self.serveOff = serveOff
    }

    public static func serveOnArguments(httpsPort: Int, target: String) -> [String] {
        ["serve", "--bg", "--https=\(httpsPort)", target]
    }

    /// The path is named: without one, `off` takes every path on the port.
    public static func serveOffArguments(httpsPort: Int) -> [String] {
        ["serve", "--https=\(httpsPort)", "--set-path=/", "off"]
    }

    /// The installed `tailscale`, each read stopped after `limit` and each
    /// change after `changeLimit`.
    public static func live(
        limit: Duration = .seconds(5), changeLimit: Duration = .seconds(10), find: @escaping @Sendable () -> String? = { installed() }
    ) -> TailscaleCLI {
        TailscaleCLI(
            status: { await run(["status", "--json"], limit: limit, find: find) },
            serveStatus: { await run(["serve", "status", "--json"], limit: limit, find: find) },
            serveOn: { port, target in
                await change(serveOnArguments(httpsPort: port, target: target), limit: changeLimit, find: find)
            },
            serveOff: { port in
                await change(serveOffArguments(httpsPort: port), limit: changeLimit, find: find)
            })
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
        let name = "tailscale " + arguments.filter { !$0.hasPrefix("-") }.joined(separator: " ")
        return await execute(arguments, name: name, limit: limit, find: find).flatMap { result in
            result.exitCode == 0
                ? .success(Data(result.stdout.utf8))
                : .failure(.failed("\(name) failed (exit code \(result.exitCode))"))
        }
    }

    private static func change(
        _ arguments: [String], limit: Duration, find: @Sendable () -> String?
    ) async -> Change {
        switch await execute(arguments, name: "tailscale serve", limit: limit, find: find) {
        case .failure(.notInstalled): return .notInstalled
        case .failure(.failed(let why)): return .failed(why)
        case .success(let result): return outcome(exitCode: result.exitCode, stderr: result.stderr)
        }
    }

    /// Only known words are looked for, and none are passed on.
    static func outcome(exitCode: Int32, stderr: String) -> Change {
        if exitCode == 0 { return .done }
        let text = stderr.lowercased()
        // `off` on a port that is off already.
        if text.contains("handler does not exist") { return .done }
        if ["permission denied", "access denied", "must be root", "operation not permitted"].contains(where: text.contains) {
            return .notPermitted
        }
        return .failed("tailscale serve failed (exit code \(exitCode))")
    }

    private static func execute(
        _ arguments: [String], name: String, limit: Duration, find: @Sendable () -> String?
    ) async -> Result<StartWorkSetupRun, Failure> {
        guard let binary = find() else { return .failure(.notInstalled) }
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
                done.resume(returning: .success(result))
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
