import Foundation
import Testing
import CrowCore
import CrowEngine
import CrowPersistence
import CrowProvider
@testable import CrowDaemon

/// CROW-782 — the terminal-independent automation providers must come up armed
/// whenever `crowd` runs. They used to be wired inside the daemon's
/// `if let sessionService` (tmux-present) branch, so a daemon started without
/// tmux on its PATH left every provider at its `{ false }` default and silently
/// disabled auto-merge, auto-respond, auto-rebase and crow:auto at once.
@Suite("Daemon tracker automation wiring (tmux-independent)")
struct TrackerAutomationWiringTests {

    /// A temp devRoot with `.claude/config.json` written from `config`.
    private func makeDevRoot(_ config: AppConfig) throws -> String {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-test-devroot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ConfigStore.saveConfig(config, devRoot: root.path)
        return root.path
    }

    @MainActor
    private func makeTracker(appState: AppState) -> IssueTracker {
        IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())
    }

    @Test @MainActor func providersReflectEnabledConfigWithoutASessionService() throws {
        var config = AppConfig()
        config.autoMergeWatcherEnabled = true
        config.autoCreateWatcherEnabled = true
        config.autoRespond.respondToChangesRequested = true
        config.autoRespond.autoRebaseAndResolveConflicts = true
        let devRoot = try makeDevRoot(config)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        let appState = AppState()
        let tracker = makeTracker(appState: appState)
        // No SessionService, no cockpit — exactly the no-tmux daemon.
        CrowDaemon.wireTrackerAutomations(tracker: tracker, appState: appState, devRoot: devRoot)

        #expect(tracker.autoMergeWatcherEnabledProvider())
        #expect(tracker.autoCreateWatcherEnabledProvider())
        #expect(tracker.respondToChangesRequestedProvider())
        #expect(tracker.autoRebaseAndResolveConflictsProvider())
    }

    @Test @MainActor func providersReflectDisabledConfig() throws {
        var config = AppConfig()
        config.autoMergeWatcherEnabled = false
        config.autoCreateWatcherEnabled = false
        // `respondToChangesRequested` ships on by default, so opt out explicitly.
        config.autoRespond.respondToChangesRequested = false
        config.autoRespond.autoRebaseAndResolveConflicts = false
        let devRoot = try makeDevRoot(config)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        let appState = AppState()
        let tracker = makeTracker(appState: appState)
        CrowDaemon.wireTrackerAutomations(tracker: tracker, appState: appState, devRoot: devRoot)

        #expect(!tracker.autoMergeWatcherEnabledProvider())
        #expect(!tracker.autoCreateWatcherEnabledProvider())
        #expect(!tracker.respondToChangesRequestedProvider())
        #expect(!tracker.autoRebaseAndResolveConflictsProvider())
    }

    @Test @MainActor func providersRereadConfigOnEveryCall() throws {
        var config = AppConfig()
        config.autoMergeWatcherEnabled = false
        let devRoot = try makeDevRoot(config)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        let appState = AppState()
        let tracker = makeTracker(appState: appState)
        CrowDaemon.wireTrackerAutomations(tracker: tracker, appState: appState, devRoot: devRoot)
        #expect(!tracker.autoMergeWatcherEnabledProvider())

        // Toggling the setting takes effect on the next poll — no daemon restart.
        config.autoMergeWatcherEnabled = true
        try ConfigStore.saveConfig(config, devRoot: devRoot)
        #expect(tracker.autoMergeWatcherEnabledProvider())
    }

    private func notification(_ frame: String?) throws -> [String: String] {
        let object = try JSONSerialization.jsonObject(with: Data(try #require(frame).utf8)) as? [String: Any]
        return try #require(object?["params"] as? [String: String])
    }

    /// The copy says what was done to the branch, whatever the setting: under
    /// `rebase`, a branch the base was already merged into is merged again and
    /// pushed without force (#1967).
    @Test(arguments: [PRUpdateStrategy.rebase, .merge])
    @MainActor func theUpdateNotificationSaysWhatWasDone(_ setting: PRUpdateStrategy) async throws {
        var config = AppConfig()
        config.autoRespond.prUpdateStrategy = setting
        let devRoot = try makeDevRoot(config)
        defer { try? FileManager.default.removeItem(atPath: devRoot) }

        let appState = AppState()
        let session = Session(name: "widgets-7")
        appState.sessions = [session]
        let tracker = makeTracker(appState: appState)
        let hub = EventHub()
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        _ = await hub.subscribe(continuation)
        CrowDaemon.wireTrackerAutomations(tracker: tracker, appState: appState, devRoot: devRoot, eventHub: hub)
        var frames = stream.makeAsyncIterator()

        tracker.onAutoRebasePushed?(session.id, "https://github.com/acme/widgets/pull/7", 7, .merge)
        let merged = try notification(await frames.next())
        #expect(merged["event"] == "autoRebasePushed")
        #expect(merged["title"] == "Branch updated — widgets-7")
        #expect(merged["body"] == "PR #7 was updated from base (merged, pushed without force).")

        tracker.onAutoRebasePushed?(session.id, "https://github.com/acme/widgets/pull/7", 7, .rebase)
        let rebased = try notification(await frames.next())
        #expect(rebased["title"] == "Branch rebased — widgets-7")
        #expect(rebased["body"] == "PR #7 was rebased onto its base and force-pushed.")

        tracker.onAutoRebaseConflicts?(session.id, "https://github.com/acme/widgets/pull/7", 7)
        let conflicts = try notification(await frames.next())
        #expect(conflicts["title"] == "Conflicts with base — widgets-7")
    }
}
