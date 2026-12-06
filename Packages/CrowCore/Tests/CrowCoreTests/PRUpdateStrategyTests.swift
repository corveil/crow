import Foundation
import Testing
@testable import CrowCore

/// CROW-1544: `autoRespond.prUpdateStrategy` and its per-workspace override.
@Suite("PR update strategy setting (CROW-1544)")
struct PRUpdateStrategyTests {
    private func decodeSettings(_ json: String) throws -> AutoRespondSettings {
        try JSONDecoder().decode(AutoRespondSettings.self, from: Data(json.utf8))
    }

    private func decodeWorkspace(_ extra: String) throws -> WorkspaceInfo {
        let json = """
            {"id":"\(UUID().uuidString)","name":"Acme","provider":"github","cli":"gh"\(extra)}
            """
        return try JSONDecoder().decode(WorkspaceInfo.self, from: Data(json.utf8))
    }

    // MARK: - Global setting

    @Test func defaultsToRebase() {
        #expect(AutoRespondSettings().prUpdateStrategy == .rebase)
        #expect(PRUpdateStrategy.default == .rebase)
    }

    /// An `autoRespond` block written before CROW-1544 has no key: it must keep
    /// today's behaviour.
    @Test func oldConfigDecodesToRebase() throws {
        let old = try decodeSettings("""
            {"respondToChangesRequested":true,"respondToFailedChecks":false,
             "autoRebaseAndResolveConflicts":true,"autoReRequestReview":true}
            """)
        #expect(old.prUpdateStrategy == .rebase)
        #expect(old.autoRebaseAndResolveConflicts == true)
    }

    @Test func wholeOldAppConfigDecodesToRebase() throws {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data("""
            {"autoRespond":{"autoRebaseAndResolveConflicts":true},"workspaces":[]}
            """.utf8))
        #expect(config.autoRespond.prUpdateStrategy == .rebase)
        #expect(config.prUpdateStrategy(forWorkspaceNamed: nil) == .rebase)
    }

    @Test func mergeRoundTrips() throws {
        let settings = AutoRespondSettings(prUpdateStrategy: .merge)
        let data = try JSONEncoder().encode(settings)
        #expect(String(decoding: data, as: UTF8.self).contains(#""prUpdateStrategy":"merge""#))
        #expect(try JSONDecoder().decode(AutoRespondSettings.self, from: data).prUpdateStrategy == .merge)
    }

    /// A hand-edited typo must not make `config.json` undecodable: a throwing
    /// decode makes `loadConfig` return nil, and writers then reset the file.
    @Test func unknownValueFallsBackToRebaseInsteadOfThrowing() throws {
        #expect(try decodeSettings(#"{"prUpdateStrategy":"squash"}"#).prUpdateStrategy == .rebase)
        #expect(try decodeSettings(#"{"prUpdateStrategy":42}"#).prUpdateStrategy == .rebase)
        #expect(try decodeSettings(#"{"prUpdateStrategy":" Merge "}"#).prUpdateStrategy == .merge)
    }

    // MARK: - Workspace override

    @Test func workspaceWithoutTheKeyHasNoOverride() throws {
        #expect(try decodeWorkspace("").prUpdateStrategy == nil)
        #expect(try decodeWorkspace(#","prUpdateStrategy":"bogus""#).prUpdateStrategy == nil)
        #expect(try decodeWorkspace(#","prUpdateStrategy":"merge""#).prUpdateStrategy == .merge)
    }

    @Test func workspaceOverrideSurvivesEncoding() throws {
        let ws = WorkspaceInfo(name: "Acme", prUpdateStrategy: .merge)
        let back = try JSONDecoder().decode(WorkspaceInfo.self, from: JSONEncoder().encode(ws))
        #expect(back.prUpdateStrategy == .merge)
    }

    @Test func workspaceOverrideBeatsTheGlobalSetting() {
        var config = AppConfig(workspaces: [
            WorkspaceInfo(name: "Strict", prUpdateStrategy: .merge),
            WorkspaceInfo(name: "Loose", prUpdateStrategy: .rebase),
            WorkspaceInfo(name: "Inherits"),
        ])
        config.autoRespond.prUpdateStrategy = .rebase
        #expect(config.prUpdateStrategy(forWorkspaceNamed: "Strict") == .merge)
        // Case-insensitive, like the other workspace-name lookups.
        #expect(config.prUpdateStrategy(forWorkspaceNamed: "strict") == .merge)
        #expect(config.prUpdateStrategy(forWorkspaceNamed: "Inherits") == .rebase)
        #expect(config.prUpdateStrategy(forWorkspaceNamed: "Nobody") == .rebase)
        #expect(config.prUpdateStrategy(forWorkspaceNamed: nil) == .rebase)

        config.autoRespond.prUpdateStrategy = .merge
        #expect(config.prUpdateStrategy(forWorkspaceNamed: "Loose") == .rebase)
        #expect(config.prUpdateStrategy(forWorkspaceNamed: "Inherits") == .merge)
        #expect(config.prUpdateStrategy(forWorkspaceNamed: nil) == .merge)
    }

    @Test func onlyRebaseRewritesHistory() {
        #expect(PRUpdateStrategy.rebase.rewritesHistory)
        #expect(!PRUpdateStrategy.merge.rewritesHistory)
    }
}
