import Foundation
import Testing
@testable import CrowGrok
@testable import CrowCore

/// The Grok Build 2.x ask-mode gate (CROW-1572). Banners are the real ones the
/// re-probe captured; the decision is fail-closed to today's 1.x line.
@Suite("GrokVersionProbe")
struct GrokVersionProbeTests {

    @Test func unifiedTwoPointXBannerPinsAskMode() {
        let pin = GrokVersionProbe.decide(
            versionOutput: "grok 2.0.7 (11c359439e88, public 1.0.98) [unified]\n")
        #expect(pin.pinsAskMode)
        #expect(pin.detected == AgentSemVer(2, 0, 7))
        #expect(pin.logLine.contains("--permission-mode default"))
    }

    @Test func firstUnifiedReleaseQualifies() {
        #expect(GrokVersionProbe.decide(versionOutput: "grok 2.0.5 (abc) [unified]").pinsAskMode)
        #expect(GrokVersionProbe.decide(versionOutput: "grok 2.0.0").pinsAskMode)
    }

    @Test func legacyOneXBannersKeepTodaysLine() {
        for banner in [
            "grok 1.0.98 (11c359439e88)",
            "grok 1.0.67 (2fe064390d07) [stable]",
            "grok 1.0.5",
        ] {
            let pin = GrokVersionProbe.decide(versionOutput: banner)
            #expect(!pin.pinsAskMode, "\(banner)")
            #expect(pin.detected != nil)
            #expect(pin.logLine.contains("unchanged"))
        }
    }

    /// A pre-release of 2.0.0 is not 2.0.0 (`AgentSemVer` precedence).
    @Test func twoPointZeroPreReleaseDoesNotQualify() {
        #expect(!GrokVersionProbe.decide(versionOutput: "grok 2.0.0-alpha.3").pinsAskMode)
    }

    /// Spawn failure / timeout yield `""`; a foreign banner has no version.
    @Test func unreadableOutputFailsClosed() {
        #expect(GrokVersionProbe.decide(versionOutput: "") == .unpinned)
        #expect(GrokVersionProbe.decide(versionOutput: "Grok CLI v-next") == .unpinned)
        #expect(GrokVersionProbe.PermissionPin.unpinned.logLine.contains("unreadable"))
    }

    @Test func probeReadsVersionFlag() async {
        let pin = await GrokVersionProbe.probe(
            binaryPath: "/opt/homebrew/bin/grok",
            runner: VersionRunner(output: "grok 2.0.6 (deadbeef, public 1.0.97) [unified]"))
        #expect(pin.pinsAskMode)
        #expect(pin.detected == AgentSemVer(2, 0, 6))
    }

    /// A `grok` that never answers must not stall boot, and lands on today's line.
    @Test func probeTimeoutFailsClosed() async {
        let pin = await GrokVersionProbe.probe(
            binaryPath: "/opt/homebrew/bin/grok",
            runner: HangingRunner(),
            timeoutNanos: 50_000_000)
        #expect(pin == .unpinned)
    }
}

/// Answers `grok --version` only; any other arg is a test bug.
private struct VersionRunner: ShellRunner {
    let output: String
    func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
        #expect(Array(args.dropFirst()) == ["--version"])
        return output
    }
}

private struct HangingRunner: ShellRunner {
    func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        return ""
    }
}
