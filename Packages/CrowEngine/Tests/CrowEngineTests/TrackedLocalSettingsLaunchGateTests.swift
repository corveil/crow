import Testing
import CrowCore
@testable import CrowEngine

/// CROW-1785: which launches hide Crow's `.claude/settings.local.json` writes
/// from git when the repo tracks that file. The git side is covered by
/// CrowGit's `TrackedLocalSettingsTests`.
@Suite("Tracked settings.local.json launch gate (CROW-1785)")
struct TrackedLocalSettingsLaunchGateTests {
    /// Work and job sessions commit and get auto-rebased.
    @Test func workAndJobSessionsAreProtected() {
        #expect(AgentLaunchController.shouldProtectTrackedLocalSettings(sessionKind: .work))
        #expect(AgentLaunchController.shouldProtectTrackedLocalSettings(sessionKind: .job))
    }

    /// A review clone never commits or rebases; a Manager runs in the dev root.
    @Test func reviewAndManagerSessionsAreLeftAlone() {
        #expect(!AgentLaunchController.shouldProtectTrackedLocalSettings(sessionKind: .review))
        #expect(!AgentLaunchController.shouldProtectTrackedLocalSettings(sessionKind: .manager))
    }
}
