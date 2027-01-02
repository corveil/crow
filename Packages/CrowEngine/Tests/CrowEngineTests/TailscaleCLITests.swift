import Foundation
import Testing
@testable import CrowEngine

/// ADR 0055: running `tailscale`, with a script in its place.
@Suite("Tailscale command")
struct TailscaleCLITests {
    private func script(_ body: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailscale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("fake-tailscale")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    @Test func readsStdoutOnlyAndRunsOnlyTheTwoReads() async throws {
        let path = try script(#"echo "Warning: client version differs" >&2; echo "$* cli=$TAILSCALE_BE_CLI""#)
        let cli = TailscaleCLI.live(limit: .seconds(30), find: { path })
        #expect(await cli.status() == .success(Data("status --json cli=1\n".utf8)))
        #expect(await cli.serveStatus() == .success(Data("serve status --json cli=1\n".utf8)))
    }

    @Test func aFailureNeverRepeatsWhatTailscalePrinted() async throws {
        let path = try script("echo 'tskey-auth-TESTTEST'; echo 'https://login.example/a/TEST' >&2; exit 3")
        let cli = TailscaleCLI.live(limit: .seconds(30), find: { path })
        #expect(await cli.status() == .failure(.failed("tailscale status failed (exit code 3)")))
    }

    @Test func aCommandThatHangsIsGivenUp() async throws {
        let path = try script("trap '' TERM; sleep 20")
        let cli = TailscaleCLI.live(limit: .milliseconds(200), find: { path })
        #expect(await cli.status() == .failure(.failed("tailscale status didn't answer in time")))
    }

    @Test func notInstalledIsSaid() async {
        #expect(await TailscaleCLI.live(find: { nil }).status() == .failure(.notInstalled))
        #expect(await TailscaleCLI.live(find: { nil }).serveOn(443, "http://127.0.0.1:8787") == .notInstalled)
    }

    // MARK: The one route Crow sets up (ADR 0056)

    @Test func theTwoChangesAreExactlyThese() async throws {
        let path = try script(#"echo "$*" >> "$0.log""#)
        let cli = TailscaleCLI.live(changeLimit: .seconds(30), find: { path })
        #expect(await cli.serveOn(8443, "http://127.0.0.1:8787") == .done)
        #expect(await cli.serveOff(8443) == .done)
        // Private to the tailnet, and `off` names its path: without one it
        // takes other apps' paths on the port too.
        #expect(try String(contentsOfFile: path + ".log", encoding: .utf8) == """
        serve --bg --https=8443 http://127.0.0.1:8787
        serve --https=8443 --set-path=/ off

        """)
    }

    @Test func aChangeThatFailsSaysWhyInCrowsWords() {
        func outcome(_ stderr: String) -> TailscaleCLI.Change { TailscaleCLI.outcome(exitCode: 1, stderr: stderr) }
        #expect(outcome("sending serve config: Access denied: serve config denied") == .notPermitted)
        #expect(outcome("error: failed to remove web serve: handler does not exist") == .done)
        #expect(outcome("visit https://login.example/a/TEST tskey-auth-TESTTEST")
            == .failed("tailscale serve failed (exit code 1)"))
    }

    /// Without HTTPS on the tailnet, `tailscale serve` prints a link and waits.
    @Test func aChangeThatWaitsForSomeoneIsGivenUp() async throws {
        let path = try script("sleep 20")
        let cli = TailscaleCLI.live(changeLimit: .milliseconds(200), find: { path })
        #expect(await cli.serveOn(443, "http://127.0.0.1:8787") == .failed("tailscale serve didn't answer in time"))
    }
}
