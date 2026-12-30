import Foundation
import Testing
@testable import CrowCore

@Test func appConfigRoundTrip() throws {
    let config = AppConfig(
        workspaces: [
            WorkspaceInfo(name: "TestOrg", provider: "github", cli: "gh", alwaysInclude: ["repo1"]),
            WorkspaceInfo(name: "GitLabOrg", provider: "gitlab", cli: "glab", host: "gitlab.example.com"),
        ],
        defaults: ConfigDefaults(provider: "gitlab", cli: "glab", branchPrefix: "fix/", excludeDirs: ["vendor"], excludeReviewRepos: ["zarf-dev/zarf", "bmlt-enabled/yap"], excludeTicketRepos: ["org/hidden-repo"], binaries: ["codex": "/tmp/codex"]),
        notifications: NotificationSettings(globalMute: true),
        sidebar: SidebarSettings(hideSessionDetails: true)
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

    #expect(decoded.workspaces.count == 2)
    #expect(decoded.workspaces[0].name == "TestOrg")
    #expect(decoded.workspaces[0].alwaysInclude == ["repo1"])
    #expect(decoded.workspaces[1].host == "gitlab.example.com")
    #expect(decoded.defaults.provider == "gitlab")
    #expect(decoded.defaults.branchPrefix == "fix/")
    #expect(decoded.defaults.excludeDirs == ["vendor"])
    #expect(decoded.defaults.excludeReviewRepos == ["zarf-dev/zarf", "bmlt-enabled/yap"])
    #expect(decoded.defaults.excludeTicketRepos == ["org/hidden-repo"])
    #expect(decoded.defaults.binaries == ["codex": "/tmp/codex"])
    #expect(decoded.notifications.globalMute == true)
    #expect(decoded.sidebar.hideSessionDetails == true)
}

/// `defaults.binaries` decodes from explicit JSON and is keyed by
/// `AgentKind.rawValue` (CROW-484).
@Test func configDefaultsBinariesDecodesFromJSON() throws {
    let json = #"""
        {
            "defaults": {
                "binaries": {
                    "codex":       "/Users/me/.nvm/versions/node/v22/bin/codex",
                    "cursor":      "/Users/me/.bun/bin/agent",
                    "claude-code": "/Users/me/.local/bin/claude"
                }
            }
        }
        """#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.defaults.binaries["codex"] == "/Users/me/.nvm/versions/node/v22/bin/codex")
    #expect(config.defaults.binaries["cursor"] == "/Users/me/.bun/bin/agent")
    #expect(config.defaults.binaries["claude-code"] == "/Users/me/.local/bin/claude")
}

/// Missing `binaries` key decodes to an empty map (forward-compat with
/// existing config files written before CROW-484).
@Test func configDefaultsBinariesDefaultsEmpty() throws {
    let json = #"{ "defaults": { "branchPrefix": "fix/" } }"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.defaults.binaries.isEmpty)
}

@Test func appConfigDecodeFromEmptyJSON() throws {
    let json = "{}".data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.workspaces.isEmpty)
    #expect(config.defaults.provider == "github")
    #expect(config.defaults.branchPrefix == "feature/")
    #expect(config.defaults.excludeReviewRepos.isEmpty)
    #expect(config.defaults.excludeTicketRepos.isEmpty)
    #expect(config.notifications.globalMute == false)
    #expect(config.sidebar.hideSessionDetails == false)
    #expect(config.remoteControlEnabled == false)
    #expect(config.managerAutoPermissionMode == true)
    #expect(config.attributionTrailers == true)
    #expect(config.attributionModel == true)
    #expect(config.autoMergeWatcherEnabled == false)
    #expect(config.autoCreateWatcherEnabled == false)
    #expect(config.reviewInProgressLabelEnabled == false)
    #expect(config.autoKickoff == AutoKickoffSettings(enabled: false, dailyLimit: 3))
    #expect(config.cleanup.enabled == false)
    #expect(config.cleanup.retentionHours == 24)
}

@Test func appConfigAutoMergeWatcherEnabledRoundTrip() throws {
    var config = AppConfig()
    config.autoMergeWatcherEnabled = true

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.autoMergeWatcherEnabled == true)

    config.autoMergeWatcherEnabled = false
    let data2 = try JSONEncoder().encode(config)
    let decoded2 = try JSONDecoder().decode(AppConfig.self, from: data2)
    #expect(decoded2.autoMergeWatcherEnabled == false)
}

/// Auto kick-off for the backlog brief (#1608) is off unless a config says
/// otherwise, and a broken block never fails the whole config.
@Test func appConfigAutoKickoffDecodes() throws {
    let missing = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"workspaces":[]}"#.utf8))
    #expect(missing.autoKickoff == AutoKickoffSettings())
    #expect(missing.autoKickoff.enabled == false)

    let partial = try JSONDecoder().decode(
        AppConfig.self, from: Data(#"{"autoKickoff":{"enabled":true}}"#.utf8))
    #expect(partial.autoKickoff == AutoKickoffSettings(enabled: true, dailyLimit: 3))

    let wrongType = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"autoKickoff":true}"#.utf8))
    #expect(wrongType.autoKickoff == AutoKickoffSettings())

    let badField = try JSONDecoder().decode(
        AppConfig.self, from: Data(#"{"autoKickoff":{"enabled":true,"dailyLimit":"three"}}"#.utf8))
    #expect(badField.autoKickoff == AutoKickoffSettings(enabled: true, dailyLimit: 3))

    var config = AppConfig()
    config.autoKickoff = AutoKickoffSettings(enabled: true, dailyLimit: 6)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
    #expect(decoded.autoKickoff == config.autoKickoff)
}

@Test func autoKickoffLimitIsClamped() {
    #expect(AutoKickoffSettings(dailyLimit: 0).effectiveDailyLimit == 1)
    #expect(AutoKickoffSettings(dailyLimit: 3).effectiveDailyLimit == 3)
    #expect(AutoKickoffSettings(dailyLimit: 99).effectiveDailyLimit == 25)
}

@Test func appConfigAutoMergeWatcherDefaultsOffWhenKeyMissing() throws {
    // Legacy configs without the key must default to off — the watcher is
    // opt-in so users explicitly enable Crow to act on the crow:merge label.
    let json = #"{"workspaces":[]}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.autoMergeWatcherEnabled == false)
}

@Test func appConfigMigratesLegacyAutoRebaseWatcherEnabled() throws {
    // CROW-551: the top-level `autoRebaseWatcherEnabled` moved into
    // `autoRespond.autoRebaseAndResolveConflicts`. An existing opt-in carries
    // forward across the upgrade.
    let json = #"{"autoRebaseWatcherEnabled": true}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.autoRespond.autoRebaseAndResolveConflicts == true)

    // Re-encoding drops the legacy key, so a later opt-out sticks.
    let reencoded = try JSONEncoder().encode(config)
    let reencodedJSON = String(data: reencoded, encoding: .utf8)!
    #expect(!reencodedJSON.contains("autoRebaseWatcherEnabled"))
}

@Test func appConfigLegacyAutoRebaseWatcherTrueWinsOverExplicitNestedFalse() throws {
    // Edge case documenting the one-time upgrade semantics: when both keys
    // coexist, the legacy top-level opt-in ORs into the nested field even if
    // the nested key is explicitly false. No real pre-CROW-551 config can
    // have written the nested key, and the legacy key is dropped on the next
    // encode — so after one save an explicit nested false can no longer be
    // overridden.
    let json = #"{"autoRebaseWatcherEnabled": true, "autoRespond": {"autoRebaseAndResolveConflicts": false}}"#
        .data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.autoRespond.autoRebaseAndResolveConflicts == true)
}

@Test func appConfigLegacyAutoRebaseWatcherFalseOrMissingStaysOff() throws {
    let missing = try JSONDecoder().decode(AppConfig.self, from: #"{"workspaces":[]}"#.data(using: .utf8)!)
    #expect(missing.autoRespond.autoRebaseAndResolveConflicts == false)

    let explicitOff = try JSONDecoder().decode(AppConfig.self, from: #"{"autoRebaseWatcherEnabled": false}"#.data(using: .utf8)!)
    #expect(explicitOff.autoRespond.autoRebaseAndResolveConflicts == false)
}

@Test func appConfigAutoCreateWatcherEnabledRoundTrip() throws {
    var config = AppConfig()
    config.autoCreateWatcherEnabled = true

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.autoCreateWatcherEnabled == true)

    config.autoCreateWatcherEnabled = false
    let data2 = try JSONEncoder().encode(config)
    let decoded2 = try JSONDecoder().decode(AppConfig.self, from: data2)
    #expect(decoded2.autoCreateWatcherEnabled == false)
}

@Test func appConfigAutoCreateWatcherDefaultsOffWhenKeyMissing() throws {
    // Legacy configs without the key must default to off — the crow:auto
    // label automation is opt-in (CROW-312).
    let json = #"{"workspaces":[]}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.autoCreateWatcherEnabled == false)
}

@Test func appConfigCleanupRoundTrip() throws {
    var config = AppConfig()
    config.cleanup.enabled = true
    config.cleanup.retentionHours = 72

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.cleanup.enabled == true)
    #expect(decoded.cleanup.retentionHours == 72)
}

@Test func appConfigCleanupDefaultsWhenKeyMissing() throws {
    let json = #"{"workspaces":[]}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.cleanup.enabled == false)
    #expect(config.cleanup.retentionHours == 24)
}

@Test func appConfigTerminalRoundTrip() throws {
    // CROW-835: the two per-surface wheel-scroll knobs survive encode→decode.
    var config = AppConfig()
    config.terminal.wheelScrollLines = 5
    config.terminal.agentWheelNotches = 2

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.terminal.wheelScrollLines == 5)
    #expect(decoded.terminal.agentWheelNotches == 2)
}

@Test func appConfigTerminalDefaultsWhenKeyMissing() throws {
    // Forward-compat: a pre-CROW-835 config (no `terminal` block) decodes to the
    // historical 3 lines/notch on shells and 1 forwarded notch/notch on agents.
    let json = #"{"workspaces":[]}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.terminal.wheelScrollLines == 3)
    #expect(config.terminal.agentWheelNotches == 1)
}

@Test func appConfigTerminalPartialKeyKeepsOtherDefault() throws {
    // Only one knob present → the other stays at its default.
    let json = #"{"terminal": {"agentWheelNotches": 4}}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.terminal.wheelScrollLines == 3)
    #expect(config.terminal.agentWheelNotches == 4)
}

@Test func appConfigRemoteControlRoundTrip() throws {
    var config = AppConfig()
    config.remoteControlEnabled = true

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.remoteControlEnabled == true)
}

@Test func appConfigManagerAutoPermissionModeRoundTrip() throws {
    var config = AppConfig()
    config.managerAutoPermissionMode = false

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.managerAutoPermissionMode == false)

    config.managerAutoPermissionMode = true
    let data2 = try JSONEncoder().encode(config)
    let decoded2 = try JSONDecoder().decode(AppConfig.self, from: data2)
    #expect(decoded2.managerAutoPermissionMode == true)
}

@Test func appConfigManagerAutoPermissionModeDefaultsTrueWhenKeyMissing() throws {
    // Legacy configs without the key should opt in by default so the Manager
    // benefits from auto mode without requiring users to re-save settings.
    let json = #"{"workspaces": [], "remoteControlEnabled": false}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.managerAutoPermissionMode == true)
}

@Test func appConfigJobsAutoPermissionModeRoundTrip() throws {
    var config = AppConfig()
    config.jobsAutoPermissionMode = false

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.jobsAutoPermissionMode == false)

    config.jobsAutoPermissionMode = true
    let data2 = try JSONEncoder().encode(config)
    let decoded2 = try JSONDecoder().decode(AppConfig.self, from: data2)
    #expect(decoded2.jobsAutoPermissionMode == true)
}

@Test func appConfigJobsAutoPermissionModeDefaultsTrueWhenKeyMissing() throws {
    // Jobs are unattended by definition — legacy configs without the key opt
    // in by default so scheduled runs can execute crow/gh/git without
    // per-call approval, matching the Manager toggle's default.
    let json = #"{"workspaces": [], "remoteControlEnabled": false}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.jobsAutoPermissionMode == true)
}

@Test func appConfigReviewAutoPermissionModeRoundTrip() throws {
    var config = AppConfig()
    config.reviewAutoPermissionMode = false

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.reviewAutoPermissionMode == false)

    config.reviewAutoPermissionMode = true
    let data2 = try JSONEncoder().encode(config)
    let decoded2 = try JSONDecoder().decode(AppConfig.self, from: data2)
    #expect(decoded2.reviewAutoPermissionMode == true)
}

@Test func appConfigReviewAutoPermissionModeDefaultsTrueWhenKeyMissing() throws {
    // Reviews kick off unattended, like jobs — legacy configs without the key
    // opt in by default so the review flow can run crow/gh/git without
    // per-call approval, matching the Manager and Jobs toggles' defaults.
    let json = #"{"workspaces": [], "remoteControlEnabled": false}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.reviewAutoPermissionMode == true)
}

@Test func appConfigCoderViewAutoPermissionModeRoundTrip() throws {
    var config = AppConfig()
    config.coderViewAutoPermissionMode = true

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.coderViewAutoPermissionMode == true)

    config.coderViewAutoPermissionMode = false
    let data2 = try JSONEncoder().encode(config)
    let decoded2 = try JSONDecoder().decode(AppConfig.self, from: data2)
    #expect(decoded2.coderViewAutoPermissionMode == false)
}

@Test func appConfigCoderViewAutoPermissionModeDefaultsFalseWhenKeyMissing() throws {
    // Unlike the Manager/jobs toggles, coder views default to plan mode —
    // legacy configs without the key must NOT opt in, so existing work
    // sessions keep launching in plan mode unless the user flips the
    // Settings → Automation toggle (#586).
    let json = #"{"workspaces": [], "remoteControlEnabled": false}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.coderViewAutoPermissionMode == false)
}

@Test func appConfigDecodeWithPartialKeys() throws {
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh", "alwaysInclude": []}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.workspaces.count == 1)
    // Other fields should be defaults
    #expect(config.defaults.provider == "github")
    #expect(config.notifications.soundEnabled == true)
    #expect(config.sidebar.hideSessionDetails == false)
}

// MARK: - Partial settings blocks (CROW-814)
//
// `AppConfig.init(from:)`'s `decodeIfPresent` only tolerates a *wholly absent*
// block. Before these structs got per-key defaults, a present-but-partial one
// threw `keyNotFound`, which failed the whole AppConfig decode, which made
// `ConfigStore.loadConfig` return nil — and every config writer's `?? AppConfig()`
// fallback would then overwrite config.json with defaults, losing every
// workspace, job and credential.

@Test func telemetryConfigDecodesPartialObject() throws {
    let json = #"{"telemetry": {"enabled": true}}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.telemetry.enabled == true)
    #expect(config.telemetry.port == 4318)
    #expect(config.telemetry.retentionDays == 180)
}

@Test func cleanupConfigDecodesPartialObject() throws {
    let json = #"{"cleanup": {"enabled": true}}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.cleanup.enabled == true)
    #expect(config.cleanup.retentionHours == 24)
}

@Test func sidebarSettingsDecodesEmptyObject() throws {
    let json = #"{"sidebar": {}}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.sidebar.hideSessionDetails == false)
}

@Test func switcherSettingsDecodeDefaultsWhenAbsent() throws {
    let json = "{}".data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.switcher.enabled == true)
    #expect(config.switcher.binding == "cmd+/")
    #expect(config.switcher.captureInTerminal == true)
    #expect(config.switcher.order == .mru)
    #expect(config.switcher.preview == true)
    #expect(config.switcher.include.reviews == true)
    #expect(config.switcher.include.managers == false)
    #expect(config.switcher.include.completed == false)
}

@Test func switcherSettingsDecodesEmptyObject() throws {
    let json = #"{"switcher": {}}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.switcher.enabled == true)
    #expect(config.switcher.binding == "cmd+/")
    #expect(config.switcher.include.archived == false)
}

/// CROW-1002: a stored binding is normally the user's and survives a default
/// change — which is exactly why CROW-980's new default never reached the
/// installs that were eating Shift+Tab. The reserved chord is the one exception.
@Test func switcherSettingsKeepsStoredBindingOverDefault() throws {
    let json = #"{"switcher": {"binding": "ctrl+space"}}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.switcher.binding == "ctrl+space")
}

/// The CROW-980 default stopped being the default but stays a legal choice —
/// it takes nothing from the terminal, so there is no cause to reset it.
@Test func switcherSettingsKeepsStoredEscTabBinding() throws {
    let json = #"{"switcher": {"binding": "esc+tab"}}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.switcher.binding == "esc+tab")
}

/// CROW-1002: the pre-CROW-980 default swallows the agents' permission-mode
/// cycle in every focused terminal, so it is rewritten rather than honored.
@Test func switcherSettingsMigratesReservedShiftTabBinding() throws {
    let json = #"{"switcher": {"binding": "shift+tab", "captureInTerminal": true}}"#
        .data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)

    #expect(config.switcher.binding == "cmd+/")
    // Only the binding is rewritten — the rest of the user's switcher settings
    // are untouched.
    #expect(config.switcher.captureInTerminal == true)
}

/// The setter stores the string verbatim and the client parses it
/// case-insensitively, so casing and stray whitespace must not smuggle the
/// reserved chord past the migration.
@Test func switcherSettingsMigratesReservedBindingRegardlessOfCasing() throws {
    for stored in ["Shift+Tab", "SHIFT+TAB", " shift+tab "] {
        #expect(SwitcherSettings.isReservedBinding(stored))
        #expect(SwitcherSettings.migratedBinding(stored) == "cmd+/")
    }
    #expect(!SwitcherSettings.isReservedBinding("cmd+/"))
    #expect(!SwitcherSettings.isReservedBinding("esc+tab"))
}

/// A blank binding is "never chose one", not a chord that matches nothing.
@Test func switcherSettingsTreatsBlankBindingAsUnset() throws {
    #expect(SwitcherSettings.migratedBinding(nil) == "cmd+/")
    #expect(SwitcherSettings.migratedBinding("") == "cmd+/")
    #expect(SwitcherSettings.migratedBinding("   ") == "cmd+/")
}

@Test func telemetryCleanupSidebarSurviveFullRoundTrip() throws {
    let config = AppConfig(
        sidebar: SidebarSettings(hideSessionDetails: true),
        telemetry: TelemetryConfig(enabled: true, port: 4319, retentionDays: 30),
        cleanup: CleanupConfig(enabled: true, retentionHours: 72)
    )

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

    #expect(decoded.telemetry.enabled == true)
    #expect(decoded.telemetry.port == 4319)
    #expect(decoded.telemetry.retentionDays == 30)
    #expect(decoded.cleanup.enabled == true)
    #expect(decoded.cleanup.retentionHours == 72)
    #expect(decoded.sidebar.hideSessionDetails == true)
}

@Test func appConfigIgnoresUnknownKeys() throws {
    let json = """
    {"futureFeature": true, "workspaces": []}
    """.data(using: .utf8)!
    // Should not throw
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces.isEmpty)
}

@Test func appConfigEquality() {
    let a = AppConfig()
    let b = AppConfig()
    #expect(a == b)

    var c = AppConfig()
    c.defaults.branchPrefix = "fix/"
    #expect(a != c)
}

@Test func configDefaultsDecodeWithoutExcludeReviewRepos() throws {
    let json = """
    {"defaults": {"provider": "github", "cli": "gh", "branchPrefix": "feature/", "excludeDirs": ["node_modules"]}}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.defaults.excludeReviewRepos.isEmpty)
    #expect(config.defaults.excludeTicketRepos.isEmpty)
    #expect(config.defaults.excludeDirs == ["node_modules"])
}

// MARK: - WorkspaceInfo

@Test func workspaceInfoDerivedCLI() {
    let github = WorkspaceInfo(name: "Test", provider: "github", cli: "gh")
    #expect(github.derivedCLI == "gh")

    let gitlab = WorkspaceInfo(name: "Test", provider: "gitlab", cli: "glab")
    #expect(gitlab.derivedCLI == "glab")

    // Even if cli is stale, derivedCLI is correct
    let stale = WorkspaceInfo(name: "Test", provider: "gitlab", cli: "gh")
    #expect(stale.derivedCLI == "glab")
}

@Test func workspaceAutoReviewReposRoundTrip() throws {
    let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "Org", autoReviewRepos: ["org/repo1", "org/repo2"])
    ])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].autoReviewRepos == ["org/repo1", "org/repo2"])
}

@Test func workspaceAutoReviewReposDefaultsEmptyWhenKeyMissing() throws {
    // Legacy configs without the key should default to empty (feature off).
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh"}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].autoReviewRepos.isEmpty)
    #expect(config.workspaces[0].alwaysInclude.isEmpty)
}

@Test func workspaceExcludeReviewReposRoundTrip() throws {
    let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "Org", excludeReviewRepos: ["org/repo1", "org/*"])
    ])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].excludeReviewRepos == ["org/repo1", "org/*"])
}

@Test func workspaceMergeWithoutReviewReposRoundTrip() throws {
    let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "Org", mergeWithoutReviewRepos: ["org/repo1", "org/*"])
    ])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].mergeWithoutReviewRepos == ["org/repo1", "org/*"])
    // The key is written, so a save can't drop it (CROW-809's failure mode).
    #expect(String(data: data, encoding: .utf8)?.contains("\"mergeWithoutReviewRepos\"") == true)
}

@Test func workspaceSelfReviewReposRoundTrip() throws {
    let config = AppConfig(workspaces: [WorkspaceInfo(name: "rm", selfReviewRepos: ["dgershman/pndr", "solo/*"])])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].selfReviewRepos == ["dgershman/pndr", "solo/*"])
    // The key is written, so a save can't drop it (CROW-809's failure mode).
    #expect(String(data: data, encoding: .utf8)?.contains("\"selfReviewRepos\"") == true)
    #expect(decoded.selfReviews(repoSlug: "solo/tool"))
}

@Test func workspaceSelfReviewReposDefaultsEmptyWhenKeyMissing() throws {
    // CROW-1766: every config written before the opt-in lacks the key. It must
    // decode cleanly to an empty list: no repo self-reviews.
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "rm", "provider": "github", "cli": "gh",
      "alwaysInclude": ["dgershman/pndr"], "autoReviewRepos": ["dgershman/pndr"], "excludeReviewRepos": []}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].selfReviewRepos.isEmpty)
    #expect(!config.selfReviews(repoSlug: "dgershman/pndr"))
}

@Test func workspaceMergeWithoutReviewReposDefaultsEmptyWhenKeyMissing() throws {
    // CROW-1763: every config written before the opt-in lacks the key. It must
    // decode cleanly to an empty list, so the direct-merge fallback keeps
    // requiring an approval.
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh",
      "alwaysInclude": ["org/a"], "autoReviewRepos": ["org/b"], "excludeReviewRepos": []}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].mergeWithoutReviewRepos.isEmpty)
    #expect(config.workspaces[0].autoReviewRepos == ["org/b"])
    #expect(!config.mergesWithoutReview(repoSlug: "org/a"))
}

@Test func workspaceExcludeReviewReposDefaultsEmptyWhenKeyMissing() throws {
    // Legacy configs without the key should default to empty (feature off).
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh"}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].excludeReviewRepos.isEmpty)
}

@Test func effectiveExcludeReviewReposUnionsGlobalAndWorkspaces() {
    // Effective set is the global default unioned with every workspace's list.
    var config = AppConfig(workspaces: [
        WorkspaceInfo(name: "Org1", excludeReviewRepos: ["ws1/repo"]),
        WorkspaceInfo(name: "Org2"), // empty — contributes nothing
        WorkspaceInfo(name: "Org3", excludeReviewRepos: ["ws3/*"])
    ])
    config.defaults.excludeReviewRepos = ["global/*"]

    let effective = config.effectiveExcludeReviewRepos
    #expect(effective.contains("global/*"))
    #expect(effective.contains("ws1/repo"))
    #expect(effective.contains("ws3/*"))

    // A repo excluded by any workspace (or the global default) is matched.
    #expect(repoMatchesPatterns("ws1/repo", patterns: effective) == true)
    #expect(repoMatchesPatterns("global/anything", patterns: effective) == true)
    #expect(repoMatchesPatterns("ws3/something", patterns: effective) == true)
    // A repo excluded by no one is not matched.
    #expect(repoMatchesPatterns("other/repo", patterns: effective) == false)
}

@Test func effectiveExcludeReviewReposEmptyWhenNothingConfigured() {
    // No global and no per-workspace exclusions → empty effective set, no filtering.
    let config = AppConfig(workspaces: [WorkspaceInfo(name: "Org")])
    #expect(config.effectiveExcludeReviewRepos.isEmpty)
}

@Test func workspaceCustomInstructionsRoundTrip() throws {
    let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "Org", customInstructions: "Always run npm test before committing")
    ])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].customInstructions == "Always run npm test before committing")
}

@Test func workspaceCustomInstructionsDefaultsNilWhenKeyMissing() throws {
    // Legacy configs without the key should default to nil.
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh"}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].customInstructions == nil)
}

@Test func workspaceJiraStatusMapRoundTrip() throws {
    let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "Org", taskProvider: "jira",
                      jiraStatusMap: ["In Progress": "In Development", "Ready": "To Do"])
    ])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].jiraStatusMap?["In Progress"] == "In Development")
    #expect(decoded.workspaces[0].jiraStatusMap?["Ready"] == "To Do")
}

@Test func workspaceJiraStatusMapDefaultsNilWhenKeyMissing() throws {
    // Legacy/non-Jira configs without the key default to nil (use built-in defaults).
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh"}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].jiraStatusMap == nil)
}

// MARK: - sessionEnv (CROW-809)
//
// `WorkspaceInfo.encode(to:)` is synthesized from `CodingKeys`, so a key absent
// from that list is not merely ignored on read — it is *deleted* on the next
// write. `sessionEnv` was in exactly that state: `skills/crow-workspace/setup.sh`
// reads `.workspaces[].sessionEnv` with jq and the skill documents it, but the
// model had no such field, so every Settings save silently dropped it and the
// jq read then returned empty with no error. These pin the round-trip.

@Test func workspaceSessionEnvSurvivesEncodeDecode() throws {
    let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "Org", sessionEnv: ["AWS_PROFILE": "dev", "NODE_ENV": "development"])
    ])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].sessionEnv == ["AWS_PROFILE": "dev", "NODE_ENV": "development"])
}

/// The regression proper: a hand-authored `sessionEnv` read off disk must still
/// be there after the re-encode that every config write performs.
@Test func workspaceSessionEnvSurvivesAConfigRewrite() throws {
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org",
      "provider": "github", "cli": "gh", "sessionEnv": {"AWS_PROFILE": "dev"}}]}
    """.data(using: .utf8)!
    let loaded = try JSONDecoder().decode(AppConfig.self, from: json)
    let rewritten = try JSONDecoder().decode(
        AppConfig.self, from: try JSONEncoder().encode(loaded))
    #expect(rewritten.workspaces[0].sessionEnv == ["AWS_PROFILE": "dev"])
}

@Test func workspaceSessionEnvDefaultsNilWhenKeyMissing() throws {
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh"}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].sessionEnv == nil)
}

/// Every field `crow workspace` can write must survive a round-trip together —
/// a field added to the struct but forgotten in `CodingKeys` would pass its own
/// in-memory test and still be dropped on save.
@Test func workspaceFullRoundTripKeepsEveryField() throws {
    let workspace = WorkspaceInfo(
        name: "Org", provider: "gitlab", cli: "glab", host: "gitlab.acme.io",
        alwaysInclude: ["acme/api"], autoReviewRepos: ["acme/web"],
        excludeReviewRepos: ["acme/legacy"], customInstructions: "Run make test.",
        reviewBlockingSeverities: [.red],
        taskProvider: "jira", jiraProjectKey: "PROPS", jiraJQL: "assignee = currentUser()",
        jiraSite: "acme.atlassian.net", jiraStatusMap: ["In Progress": "In Dev"],
        sessionEnv: ["AWS_PROFILE": "dev"],
        uploadSessionLogs: true,
        gateway: WorkspaceGateway(baseURL: "https://gw.acme.io", customHeaders: ["X-Key": "sk-1"]))
    let data = try JSONEncoder().encode(AppConfig(workspaces: [workspace]))
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0] == workspace)
}

// MARK: - Per-workspace session-log opt-in (CROW-1066)

@Test func workspaceUploadSessionLogsRoundTrip() throws {
    let config = AppConfig(workspaces: [WorkspaceInfo(name: "Org", uploadSessionLogs: true)])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].uploadSessionLogs == true)
}

@Test func workspaceUploadSessionLogsDefaultsFalseWhenKeyMissing() throws {
    // A config written before the flag existed must opt OUT, keeping the feature
    // OFF by default.
    let json = """
    {"workspaces": [{"id": "11111111-2222-3333-4444-555555555555", "name": "Org", "provider": "github", "cli": "gh"}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].uploadSessionLogs == false)
}

// MARK: - Review blocking severities (CROW-963)

@Test func workspaceReviewBlockingSeveritiesRoundTrip() throws {
    let config = AppConfig(workspaces: [
        WorkspaceInfo(name: "Org", reviewBlockingSeverities: [.red])
    ])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].reviewBlockingSeverities == [.red])
    #expect(decoded.workspaces[0].effectiveReviewBlockingSeverities == [.red])
}

@Test func workspaceReviewBlockingSeveritiesDefaultsNilWhenKeyMissing() throws {
    // The whole safety property of CROW-963: a config written before the setting
    // existed must resolve to today's behaviour (red + yellow), NOT to an empty
    // blocking set, which would approve every review.
    let json = """
    {"workspaces": [{"id": "11111111-2222-3333-4444-555555555555", "name": "Org", "provider": "github", "cli": "gh"}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].reviewBlockingSeverities == nil)
    #expect(config.workspaces[0].effectiveReviewBlockingSeverities == [.red, .yellow])
}

@Test func workspaceReviewBlockingSeveritiesUnsetKeyIsOmittedOnSave() throws {
    // `--clear-review-blocking-severities` stores nil, and nil must encode as an
    // ABSENT key rather than `null`: a null would have to decode back to
    // something, and "explicitly nothing" is exactly the state that means approve
    // every review. Same reason `crow agents set --clear` removes its key.
    let data = try JSONEncoder().encode(AppConfig(workspaces: [WorkspaceInfo(name: "Org")]))
    let text = String(data: data, encoding: .utf8) ?? ""
    #expect(!text.contains("reviewBlockingSeverities"))
}

@Test func workspaceReviewBlockingSeveritiesDecodeIsLenient() throws {
    // A hand-edited config must still LOAD. A throwing decode here would make
    // ConfigStore.loadConfig return nil, at which point every writer's
    // `?? AppConfig()` fallback rewrites config.json with defaults and takes
    // every workspace, job and gateway with it. Unknown values are dropped and an
    // empty result falls back to the default; rejecting bad input is the write
    // path's job, not the decoder's.
    func decodeSeverities(_ literal: String) throws -> WorkspaceInfo {
        let json = """
        {"workspaces": [{"id": "11111111-2222-3333-4444-555555555555", "name": "Org",
          "provider": "github", "cli": "gh", "reviewBlockingSeverities": \(literal)}]}
        """.data(using: .utf8)!
        return try JSONDecoder().decode(AppConfig.self, from: json).workspaces[0]
    }

    // Unknown severity dropped, known one kept.
    #expect(try decodeSeverities(#"["red", "chartreuse"]"#).reviewBlockingSeverities == [.red])
    // Case and padding tolerated — the web and CLI both normalize, but a
    // hand-edited file might not.
    #expect(try decodeSeverities(#"[" RED ", "Yellow"]"#).reviewBlockingSeverities == [.red, .yellow])
    // Order canonicalized so `[yellow, red]` compares equal to the default.
    #expect(try decodeSeverities(#"["yellow", "red"]"#).reviewBlockingSeverities == [.red, .yellow])
    // An empty list, or one that becomes empty, means "unset" — never "nothing
    // blocks".
    #expect(try decodeSeverities("[]").reviewBlockingSeverities == nil)
    #expect(try decodeSeverities("[]").effectiveReviewBlockingSeverities == [.red, .yellow])
    #expect(try decodeSeverities(#"["mauve"]"#).reviewBlockingSeverities == nil)
    #expect(try decodeSeverities(#"["mauve"]"#).effectiveReviewBlockingSeverities == [.red, .yellow])
}

// MARK: - Provider domains (CROW-809)

/// The CLI's `--provider` / `--task-provider` rejection messages and the
/// `workspace-*` handler's validation both read these, so they are the one
/// source for what a workspace may be set to.
@Test func workspaceProviderDomainsComeFromTheProviderEnum() {
    // Task-only providers have no git surface, so they're never a code provider.
    #expect(WorkspaceInfo.validProviders == ["github", "gitlab"])
    #expect(Set(WorkspaceInfo.validTaskProviders) == Set(Provider.allCases.map(\.rawValue)))
    for provider in WorkspaceInfo.validProviders {
        #expect(Provider(rawValue: provider)?.isTaskOnly == false)
    }
}

/// CROW-1068: a legacy config carrying the retired `corveil` task provider
/// decodes to nil ("follow the code provider") rather than an unmatched value
/// that would silently blank the workspace's board.
@Test func legacyCorveilTaskProviderDecodesToFollowCodeProvider() throws {
    let json = #"""
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org",
      "provider": "github", "cli": "gh", "taskProvider": "corveil"}]}
    """#.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(decoded.workspaces[0].taskProvider == nil)
    #expect(decoded.workspaces[0].derivedTaskProvider == "github")
}

@Test func workspaceNameValidation() {
    // Valid name
    #expect(WorkspaceInfo.validateName("MyOrg", existingNames: []) == nil)

    // Empty name
    #expect(WorkspaceInfo.validateName("", existingNames: []) != nil)

    // Duplicate name (case-insensitive)
    #expect(WorkspaceInfo.validateName("MyOrg", existingNames: ["myorg"]) != nil)
    #expect(WorkspaceInfo.validateName("MYORG", existingNames: ["MyOrg"]) != nil)

    // Filesystem-unsafe characters
    #expect(WorkspaceInfo.validateName("My/Org", existingNames: []) != nil)
    #expect(WorkspaceInfo.validateName("My:Org", existingNames: []) != nil)

    // Path-traversal names (would escape devRoot)
    #expect(WorkspaceInfo.validateName(".", existingNames: []) != nil)
    #expect(WorkspaceInfo.validateName("..", existingNames: []) != nil)
    // A name merely containing a dot is still fine.
    #expect(WorkspaceInfo.validateName("my.org", existingNames: []) == nil)

    // Valid with existing names that don't conflict
    #expect(WorkspaceInfo.validateName("NewOrg", existingNames: ["OtherOrg"]) == nil)
}

// MARK: - ConfigDefaults

@Test func branchPrefixValidation() {
    // Valid prefixes
    #expect(ConfigDefaults.isValidBranchPrefix("feature/") == true)
    #expect(ConfigDefaults.isValidBranchPrefix("fix/") == true)
    #expect(ConfigDefaults.isValidBranchPrefix("") == true) // empty allowed

    // Invalid prefixes
    #expect(ConfigDefaults.isValidBranchPrefix("feature branch/") == false)  // space
    #expect(ConfigDefaults.isValidBranchPrefix("feature~/") == false)        // tilde
    #expect(ConfigDefaults.isValidBranchPrefix("feature^/") == false)        // caret
    #expect(ConfigDefaults.isValidBranchPrefix("feature:/") == false)        // colon
    #expect(ConfigDefaults.isValidBranchPrefix("feature?/") == false)        // question mark
    #expect(ConfigDefaults.isValidBranchPrefix("feature*/") == false)        // asterisk
    #expect(ConfigDefaults.isValidBranchPrefix("feature[/") == false)        // bracket
    #expect(ConfigDefaults.isValidBranchPrefix("feat..ure/") == false)       // consecutive dots
    #expect(ConfigDefaults.isValidBranchPrefix("feature.") == false)         // trailing dot
    #expect(ConfigDefaults.isValidBranchPrefix("feature@{/") == false)       // @{
}

// MARK: - Repo Exclude Pattern Matching

@Test func repoExcludeExactMatch() {
    #expect(repoMatchesPatterns("org/repo", patterns: ["org/repo"]) == true)
    #expect(repoMatchesPatterns("org/repo", patterns: ["org/other"]) == false)
}

@Test func repoExcludeCaseInsensitive() {
    #expect(repoMatchesPatterns("Org/Repo", patterns: ["org/repo"]) == true)
    #expect(repoMatchesPatterns("org/repo", patterns: ["ORG/REPO"]) == true)
}

@Test func repoExcludeWildcardSuffix() {
    #expect(repoMatchesPatterns("org/repo", patterns: ["org/*"]) == true)
    #expect(repoMatchesPatterns("org/other", patterns: ["org/*"]) == true)
    #expect(repoMatchesPatterns("different/repo", patterns: ["org/*"]) == false)
}

@Test func repoExcludeWildcardPrefix() {
    #expect(repoMatchesPatterns("org/repo", patterns: ["*/repo"]) == true)
    #expect(repoMatchesPatterns("other/repo", patterns: ["*/repo"]) == true)
    #expect(repoMatchesPatterns("org/other", patterns: ["*/repo"]) == false)
}

@Test func repoExcludeWildcardOnly() {
    #expect(repoMatchesPatterns("org/repo", patterns: ["*"]) == true)
}

@Test func repoExcludeMultiplePatterns() {
    let patterns = ["org/specific", "other-org/*"]
    #expect(repoMatchesPatterns("org/specific", patterns: patterns) == true)
    #expect(repoMatchesPatterns("other-org/anything", patterns: patterns) == true)
    #expect(repoMatchesPatterns("org/different", patterns: patterns) == false)
}

@Test func repoExcludeEmptyPatterns() {
    #expect(repoMatchesPatterns("org/repo", patterns: []) == false)
}

@Test func repoMiddleWildcard() {
    #expect(repoMatchesPatterns("org/prefix-foo", patterns: ["org/prefix-*"]) == true)
    #expect(repoMatchesPatterns("org/prefix-bar-baz", patterns: ["org/prefix-*"]) == true)
    #expect(repoMatchesPatterns("org/other", patterns: ["org/prefix-*"]) == false)
}

@Test func repoSuffixWildcard() {
    #expect(repoMatchesPatterns("org/foo-suffix", patterns: ["*-suffix"]) == true)
    #expect(repoMatchesPatterns("org/bar-suffix", patterns: ["*-suffix"]) == true)
    #expect(repoMatchesPatterns("org/suffix-bar", patterns: ["*-suffix"]) == false)
}

@Test func appConfigDecodesLegacyExperimentalTmuxBackendKey() throws {
    // Old configs predating #301 carry `experimentalTmuxBackend`. The key
    // no longer exists on `AppConfig`, but decode must still succeed —
    // unknown keys are silently ignored, and the rest of the config loads.
    let json = #"{"workspaces":[],"experimentalTmuxBackend":true}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces.isEmpty)
    // Re-encoding drops the legacy key — that's the expected migration.
    let reencoded = try JSONEncoder().encode(config)
    let reencodedString = String(data: reencoded, encoding: .utf8) ?? ""
    #expect(!reencodedString.contains("experimentalTmuxBackend"))
}

@Test func appConfigAttributionTrailersRoundTrip() throws {
    var config = AppConfig()
    config.attributionTrailers = false

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.attributionTrailers == false)

    config.attributionTrailers = true
    let data2 = try JSONEncoder().encode(config)
    let decoded2 = try JSONDecoder().decode(AppConfig.self, from: data2)
    #expect(decoded2.attributionTrailers == true)
}

@Test func appConfigAttributionTrailersDefaultsTrueWhenKeyMissing() throws {
    // Legacy configs without the key opt in by default — matches the behavior
    // users see when they install the feature without touching settings.
    let json = #"{"workspaces": [], "remoteControlEnabled": false}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.attributionTrailers == true)
}

@Test func ignoreReviewLabelsRoundTrip() throws {
    let config = AppConfig(
        defaults: ConfigDefaults(ignoreReviewLabels: ["dependencies", "renovate", "automated"])
    )
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.defaults.ignoreReviewLabels == ["dependencies", "renovate", "automated"])
}

@Test func ignoreReviewLabelsDefaultsEmptyWhenKeyMissing() throws {
    let json = """
    {"defaults": {"provider": "github", "cli": "gh", "branchPrefix": "feature/", "excludeDirs": []}}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.defaults.ignoreReviewLabels.isEmpty)
}

// MARK: - defaults.binaries (CROW-482)

@Test func binariesRoundTrip() throws {
    let config = AppConfig(
        defaults: ConfigDefaults(binaries: [
            "corveil": "/Users/jane/dev/corveil/corveil",
            "soulstone": "/usr/local/bin/soulstone",
        ])
    )
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.defaults.binaries["corveil"] == "/Users/jane/dev/corveil/corveil")
    #expect(decoded.defaults.binaries["soulstone"] == "/usr/local/bin/soulstone")
}

@Test func binariesDefaultsEmptyWhenKeyMissing() throws {
    // Configs written before CROW-482 don't have `binaries` — they must still
    // decode cleanly with an empty map (forward compatibility).
    let json = """
    {"defaults": {"provider": "github", "cli": "gh", "branchPrefix": "feature/", "excludeDirs": []}}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.defaults.binaries.isEmpty)
}

@Test func corveilAutoUpdateDefaultsOnWhenKeyMissing() throws {
    let json = """
    {"defaults": {"provider": "github", "cli": "gh", "branchPrefix": "feature/", "excludeDirs": []}}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.defaults.corveilAutoUpdate)
    #expect(config.defaults.corveilVersion == "latest")
}

@Test func corveilAutoUpdateExplicitFalseStaysOff() throws {
    let json = """
    {"defaults": {"corveilAutoUpdate": false}}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.defaults.corveilAutoUpdate == false)
    #expect(config.defaults.corveilAutoUpdateOptOut == false)
}

@Test func corveilAutoUpdateOptOutMissingDecodesFalse() throws {
    let json = """
    {"defaults": {"corveilAutoUpdate": false}}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.defaults.corveilAutoUpdateOptOut == false)
}

@Test func corveilAutoUpdateOptOutRoundTrip() throws {
    let on = AppConfig(defaults: ConfigDefaults(corveilAutoUpdateOptOut: true))
    let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(on))
    #expect(decoded.defaults.corveilAutoUpdateOptOut)
}

@Test func stickyOptOutSentinelIsStickyAndIgnoresLeftoverSave() {
    // Leftover false saved unchanged — do not stamp the sentinel.
    #expect(!ConfigDefaults.stickyOptOutSentinel(
        incoming: false, stored: false, storedAutoUpdate: false, incomingAutoUpdate: false))
    // Explicit true→false is a real opt-out.
    #expect(ConfigDefaults.stickyOptOutSentinel(
        incoming: false, stored: false, storedAutoUpdate: true, incomingAutoUpdate: false))
    // Once set, a round-trip that omits it (incoming false) keeps it.
    #expect(ConfigDefaults.stickyOptOutSentinel(
        incoming: false, stored: true, storedAutoUpdate: false, incomingAutoUpdate: false))
    #expect(ConfigDefaults.stickyOptOutSentinel(
        incoming: true, stored: true, storedAutoUpdate: true, incomingAutoUpdate: true))
}

@Test func corveilAutoUpdateRoundTrip() throws {
    let config = AppConfig(
        defaults: ConfigDefaults(corveilAutoUpdate: true, corveilVersion: "v0.4.32"))
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.defaults.corveilAutoUpdate)
    #expect(decoded.defaults.corveilVersion == "v0.4.32")

    let off = AppConfig(defaults: ConfigDefaults(corveilAutoUpdate: false))
    let offDecoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(off))
    #expect(offDecoded.defaults.corveilAutoUpdate == false)
}

@Test func normalizedCorveilVersionAcceptsLatestAndTags() {
    #expect(ConfigDefaults.normalizedCorveilVersion("latest") == "latest")
    #expect(ConfigDefaults.normalizedCorveilVersion("LATEST") == "latest")
    #expect(ConfigDefaults.normalizedCorveilVersion("v0.4.32") == "v0.4.32")
    #expect(ConfigDefaults.normalizedCorveilVersion("0.4.32") == "v0.4.32")
    #expect(ConfigDefaults.normalizedCorveilVersion("v0.4.32-rc.1") == "v0.4.32-rc.1")
}

@Test func normalizedCorveilVersionRejectsPathLikeAndGarbage() {
    for bad in ["", "  ", "../escape", "v0.4.32/bin", "corveil", "v", "main"] {
        #expect(ConfigDefaults.normalizedCorveilVersion(bad) == nil, "expected '\(bad)' to be rejected")
    }
}

// MARK: - AI gateway (CROW-402)

@Test func workspaceGatewayRoundTrip() throws {
    let config = AppConfig(workspaces: [
        WorkspaceInfo(
            name: "Corveil",
            gateway: WorkspaceGateway(
                baseURL: "https://corveil.io",
                customHeaders: ["x-citadel-api-key": "op://Spotlight Prod/Citadel/api_key"]
            )
        )
    ])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.workspaces[0].gateway?.baseURL == "https://corveil.io")
    #expect(decoded.workspaces[0].gateway?.customHeaders["x-citadel-api-key"] == "op://Spotlight Prod/Citadel/api_key")
}

@Test func workspaceGatewayDefaultsNilWhenKeyMissing() throws {
    // Legacy configs without the key decode with a nil gateway.
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh"}]}
    """.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.workspaces[0].gateway == nil)
}

@Test func managerGatewayRoundTrip() throws {
    var config = AppConfig()
    config.managerGateway = WorkspaceGateway(
        baseURL: "https://corveil.io",
        customHeaders: ["x-citadel-api-key": "Bearer sk-citadel-123"]
    )
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.managerGateway?.baseURL == "https://corveil.io")
    #expect(decoded.managerGateway?.customHeaders["x-citadel-api-key"] == "Bearer sk-citadel-123")
}

@Test func managerGatewayDefaultsNilWhenKeyMissing() throws {
    let json = "{}".data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.managerGateway == nil)
}

@Test func gatewayBothEmptyDecodesAsNoGateway() throws {
    // Both fields blank/empty is allowed — it just means "no gateway".
    let json = #"{"baseURL": "", "customHeaders": {}}"#.data(using: .utf8)!
    let gateway = try JSONDecoder().decode(WorkspaceGateway.self, from: json)
    #expect(gateway.isEmpty)
}

@Test func gatewayBaseURLWithoutHeadersThrows() throws {
    // A baseURL with no headers can't authenticate — reject at parse time.
    let json = #"{"baseURL": "https://corveil.io", "customHeaders": {}}"#.data(using: .utf8)!
    #expect(throws: DecodingError.self) {
        _ = try JSONDecoder().decode(WorkspaceGateway.self, from: json)
    }
}

@Test func gatewayHeadersWithoutBaseURLThrows() throws {
    // Headers with no baseURL have nothing to attach to — reject at parse time.
    let json = #"{"baseURL": "", "customHeaders": {"x-key": "secret"}}"#.data(using: .utf8)!
    #expect(throws: DecodingError.self) {
        _ = try JSONDecoder().decode(WorkspaceGateway.self, from: json)
    }
}

@Test func malformedWorkspaceGatewayFailsConfigDecode() throws {
    // A malformed gateway inside a workspace propagates as a decode failure
    // (ConfigStore.loadConfig logs it and returns nil rather than silently
    // dropping just the bad field).
    let json = """
    {"workspaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Org", "provider": "github", "cli": "gh", "gateway": {"baseURL": "https://corveil.io", "customHeaders": {}}}]}
    """.data(using: .utf8)!
    #expect(throws: DecodingError.self) {
        _ = try JSONDecoder().decode(AppConfig.self, from: json)
    }
}

@Test func gatewayHeaderLinesRoundTrip() throws {
    let headers = ["x-b": "two", "x-a": "Bearer one"]
    let text = WorkspaceGateway.headerLines(from: headers)
    #expect(text == "x-a: Bearer one\nx-b: two")  // sorted
    #expect(WorkspaceGateway.parseHeaderLines(text) == headers)
}

@Test func gatewayParseHeaderLinesIgnoresBlankAndMalformedLines() throws {
    let text = """
    x-key: Bearer sk-1

      x-op : op://Vault/Item/field
    not-a-header-line
    : missing-name
    """
    let parsed = WorkspaceGateway.parseHeaderLines(text)
    #expect(parsed["x-key"] == "Bearer sk-1")
    #expect(parsed["x-op"] == "op://Vault/Item/field")
    #expect(parsed["not-a-header-line"] == nil)   // no colon → ignored
    #expect(parsed.count == 2)                    // ": missing-name" has empty name → ignored
}

// MARK: - Gateway header quoting rules (CROW-969)
//
// A value stored with literal surrounding quotes reaches the gateway with them
// intact and is rejected, surfacing as a bare "API error". These predicates are
// the single rule that `validateHeaderLine` (CLI) and `SecretRoutes.buildGateway`
// (RPC + web) both delegate to.

@Test func gatewayIsQuoteWrappedCatchesShellQuotingSlip() throws {
    #expect(WorkspaceGateway.isQuoteWrapped("\"Bearer sk-1\""))
    #expect(WorkspaceGateway.isQuoteWrapped("'Bearer sk-1'"))
    // Worst case: the quotes defeat `hasPrefix("op://")` in GatewayResolver, so
    // the reference is never resolved and is sent literally instead.
    #expect(WorkspaceGateway.isQuoteWrapped("\"op://Vault/Item/field\""))
}

@Test func gatewayIsQuoteWrappedRejectsEmptyQuotedString() throws {
    // Two quote characters, matching — a shell-quoted *empty* value. This would
    // store a literal 2-character credential, which is not the same thing as the
    // genuinely blank "keep the stored secret" signal below.
    #expect(WorkspaceGateway.isQuoteWrapped("\"\""))
    #expect(WorkspaceGateway.isQuoteWrapped("''"))
}

@Test func gatewayIsQuoteWrappedPassesEverythingElse() throws {
    let fine = [
        "",                          // blank = "keep the stored secret"
        "   ",                       // trims to blank, same signal
        "\"",                        // lone quote: must not match itself
        "'",
        "{\"a\":1}",                 // JSON — first `{`, last `}`
        "Bearer sk-\"abc\"-def",     // interior quotes only
        "\"abc'",                    // mismatched delimiters: not a recognizable slip
        "'abc\"",
        "abc\"",                     // one-sided
        "\"abc",
        "op://Vault/Item/field",
        "Bearer sk-plain",
    ]
    for value in fine {
        #expect(!WorkspaceGateway.isQuoteWrapped(value), "expected '\(value)' to be accepted")
    }
}

@Test func gatewayIsQuoteWrappedTrimsBeforeChecking() throws {
    // Reachable via a hand-crafted POST to /config/workspace-gateway, which
    // trims header *keys* but never values.
    #expect(WorkspaceGateway.isQuoteWrapped("  \"Bearer sk-1\"  "))
}

@Test func gatewayHeaderNameRejectsDoubleQuoteAnywhere() throws {
    // RFC 9110 field-name is a `token`, and `tchar` excludes `"` entirely — so a
    // name carrying one can never be a valid header, wherever the quote sits.
    // The leading case is the whole-line-quoted slip: `--header '"X-Api-Key: sk"'`
    // splits on the first colon, leaving neither half individually wrapped.
    #expect(WorkspaceGateway.headerNameHasStrayQuote("\"X-Api-Key"))
    #expect(WorkspaceGateway.headerNameHasStrayQuote("X-\"Api\"-Key"))
    #expect(WorkspaceGateway.headerNameHasStrayQuote("X-Api-Key\""))
}

@Test func gatewayHeaderNameRejectsOnlyLeadingSingleQuote() throws {
    #expect(WorkspaceGateway.headerNameHasStrayQuote("'X-Api-Key"))
    // Asymmetric on purpose: `'` IS a legal `tchar`, so it is rejected only where
    // no real header name has ever put one. A trailing apostrophe is legal and
    // not a recognizable quoting artifact, so it passes.
    #expect(!WorkspaceGateway.headerNameHasStrayQuote("X-Api-Key'"))
    #expect(!WorkspaceGateway.headerNameHasStrayQuote("X-Api-Key"))
    #expect(!WorkspaceGateway.headerNameHasStrayQuote(""))
}

// MARK: - Agent selection (CROW-811)
//
// `defaultAgentKind` + `agentsByKind` back `crow agents list|set` and the web
// Settings → General Agent pickers. The map is keyed by `SessionKind.rawValue`
// rather than `SessionKind` so JSON serializes it as an object literal — Swift's
// `JSONEncoder` only treats `String`/`Int`-keyed dictionaries as JSON objects.

@Test func agentSelectionSurvivesFullRoundTrip() throws {
    var config = AppConfig()
    config.defaultAgentKind = .cursor
    config.agentsByKind = ["review": .codex, "manager": .claudeCode]

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)

    #expect(decoded.defaultAgentKind == .cursor)
    #expect(decoded.agentsByKind == ["review": .codex, "manager": .claudeCode])

    // …and on the wire it really is an object, not the alternating
    // [key, value, key, value] array a non-String-keyed dictionary would produce.
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let byKind = try #require(object["agentsByKind"] as? [String: Any])
    #expect(byKind["review"] as? String == "codex")
}

/// Why `crow agents set --clear <role>` **removes** the key instead of writing a
/// null: `AgentKind` decodes from a single-value String container and
/// `AppConfig.init(from:)` decodes `agentsByKind` with `try`, not `try?`. So a
/// single null value fails the *whole* AppConfig decode — `ConfigStore.loadConfig`
/// then returns nil, every workspace, job and credential goes invisible, and each
/// writer's `?? AppConfig()` fallback stands ready to overwrite the file with
/// defaults. The web deletes the key for the same reason.
@Test func agentsByKindWithANullValueMakesTheWholeConfigUndecodable() throws {
    let json = #"{"workspaces": [], "agentsByKind": {"work": null}}"#.data(using: .utf8)!
    #expect(throws: (any Error).self) {
        _ = try JSONDecoder().decode(AppConfig.self, from: json)
    }

    // The same document without the null decodes fine — it really is the null,
    // not the surrounding shape.
    let ok = #"{"workspaces": [], "agentsByKind": {"work": "codex"}}"#.data(using: .utf8)!
    #expect(try JSONDecoder().decode(AppConfig.self, from: ok).agentsByKind == ["work": .codex])
}

@Test func removingAnAgentOverrideFallsBackToTheDefault() {
    var config = AppConfig()
    config.defaultAgentKind = .claudeCode
    config.agentsByKind = ["work": .codex]
    #expect(config.agentKind(for: .work) == .codex)

    config.agentsByKind.removeValue(forKey: "work")
    #expect(config.agentKind(for: .work) == .claudeCode)
}

@Test func agentKindResolutionPrefersTheOverrideForEveryRole() {
    for role in SessionKind.allCases {
        var config = AppConfig()
        config.defaultAgentKind = .claudeCode
        config.agentsByKind = [role.rawValue: .codex]
        #expect(config.agentKind(for: role) == .codex)
        for other in SessionKind.allCases where other != role {
            #expect(config.agentKind(for: other) == .claudeCode)
        }
    }
}

/// A 5th session kind must not be addable without the agents surface noticing —
/// `allCases` drives the per-role map `crow agents list` reports and the roles
/// `crow agents set --clear` accepts.
@Test func sessionKindAllCasesCoversEveryRole() {
    #expect(SessionKind.allCases == [.work, .review, .job, .manager])
}

// MARK: - Corveil connection (CROW-1118)

@Test func corveilConnectionFullRoundTrip() throws {
    var config = AppConfig()
    config.corveilConnection = CorveilConnection(
        baseURL: "https://corveil.example",
        clientID: "crow-client-id",
        connectedUser: CorveilConnectedUser(id: "u1", email: "me@corp.com", name: "Me"),
        orgKeys: [
            CorveilOrgKey(
                orgID: "org1", orgName: "Acme", keyID: "key1",
                keyPrefix: "sk-citadel-AbC",
                createdAt: Date(timeIntervalSince1970: 1_800_000_000)),
        ],
        oauth: CorveilOAuthTokens(
            accessToken: "at", refreshToken: "rt", registrationAccessToken: "rat",
            accessTokenExpiresAt: Date(timeIntervalSince1970: 1_900_000_000)))

    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.corveilConnection == config.corveilConnection)
}

@Test func corveilConnectionDefaultsNilWhenKeyMissing() throws {
    // A config written before the integration existed decodes with no connection.
    let json = #"{"workspaces": []}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.corveilConnection == nil)
}

@Test func corveilConnectionUnsetKeyIsOmittedOnSave() throws {
    // nil connection encodes as an ABSENT key (optional), not `null`.
    let data = try JSONEncoder().encode(AppConfig())
    let text = String(data: data, encoding: .utf8) ?? ""
    #expect(!text.contains("corveilConnection"))
}

/// Acceptance (CROW-809 lesson): the block decodes leniently — a missing key
/// never traps, and a partial object fills the rest from defaults rather than
/// failing the whole config load.
@Test func corveilConnectionDecodesLeniently() throws {
    // Only some keys present, and even a nested block (`oauth`) partially filled.
    let json = #"""
    {"corveilConnection": {"baseURL": "https://corveil.example",
      "connectedUser": {"email": "me@corp.com"},
      "oauth": {"accessToken": "at"}}}
    """#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    let conn = try #require(config.corveilConnection)
    #expect(conn.baseURL == "https://corveil.example")
    #expect(conn.clientID == "")                       // absent → default
    #expect(conn.connectedUser.email == "me@corp.com")
    #expect(conn.connectedUser.name == "")             // absent → default
    #expect(conn.orgKeys.isEmpty)                       // absent → default
    #expect(conn.oauth.accessToken == "at")
    #expect(conn.oauth.refreshToken == "")             // absent → default
    #expect(conn.oauth.accessTokenExpiresAt == nil)    // absent → nil
}

/// An empty `corveilConnection: {}` decodes to an all-default connection rather
/// than trapping — the same tolerance every other settings block has (CROW-814).
@Test func corveilConnectionDecodesEmptyObject() throws {
    let json = #"{"corveilConnection": {}}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    let conn = try #require(config.corveilConnection)
    #expect(conn.baseURL == "")
    #expect(conn.isEmpty)
}

/// The CROW-809 regression proper: every stored field must be in `CodingKeys`,
/// or the synthesized `encode(to:)` silently drops it on the next config save.
/// A full connection read off disk must still be there after the re-encode.
@Test func corveilConnectionSurvivesAConfigRewrite() throws {
    let json = #"""
    {"corveilConnection": {"baseURL": "https://corveil.example", "clientID": "cid",
      "connectedUser": {"id": "u1", "email": "me@corp.com", "name": "Me"},
      "orgKeys": [{"orgID": "org1", "orgName": "Acme", "keyID": "key1", "keyPrefix": "sk-citadel-AbC"}],
      "oauth": {"accessToken": "at", "refreshToken": "rt", "registrationAccessToken": "rat"}}}
    """#.data(using: .utf8)!
    let loaded = try JSONDecoder().decode(AppConfig.self, from: json)
    let rewritten = try JSONDecoder().decode(
        AppConfig.self, from: try JSONEncoder().encode(loaded))
    #expect(rewritten.corveilConnection == loaded.corveilConnection)
    #expect(rewritten.corveilConnection?.orgKeys.first?.keyID == "key1")
    #expect(rewritten.corveilConnection?.oauth.registrationAccessToken == "rat")
}

@Test func corveilConnectionIsEmptyReflectsClientAndAccessToken() {
    #expect(CorveilConnection().isEmpty)
    #expect(CorveilConnection(baseURL: "https://corveil.example").isEmpty)  // no client/token yet
    #expect(!CorveilConnection(clientID: "cid").isEmpty)
    #expect(!CorveilConnection(oauth: CorveilOAuthTokens(accessToken: "at")).isEmpty)
}

// MARK: - Corveil connection health (CROW-1125)

@Test func corveilHealthStateDerivesTheFourStates() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    func conn(expiresAt: Date?, needsReconnect: Bool = false) -> CorveilConnection {
        CorveilConnection(
            clientID: "cid",
            oauth: CorveilOAuthTokens(accessToken: "at", accessTokenExpiresAt: expiresAt),
            health: CorveilConnectionHealth(needsReconnect: needsReconnect))
    }

    // No connection / empty → disconnected.
    #expect(CorveilConnection().healthState(now: now) == .disconnected)
    // A token still in the future → connected.
    #expect(conn(expiresAt: now.addingTimeInterval(3600)).healthState(now: now) == .connected)
    // An unknown expiry is not evidence of a lapse → connected.
    #expect(conn(expiresAt: nil).healthState(now: now) == .connected)
    // Past its expiry → expired.
    #expect(conn(expiresAt: now.addingTimeInterval(-1)).healthState(now: now) == .expired)
    // A latched reconnect wins even when the clock hasn't reached expiry.
    #expect(
        conn(expiresAt: now.addingTimeInterval(3600), needsReconnect: true)
            .healthState(now: now) == .revoked)

    // Only expired/revoked ask the user to reconnect.
    #expect(!CorveilConnectionState.connected.needsReconnect)
    #expect(!CorveilConnectionState.disconnected.needsReconnect)
    #expect(CorveilConnectionState.expired.needsReconnect)
    #expect(CorveilConnectionState.revoked.needsReconnect)
}

@Test func corveilHealthDecodesTolerantlyAndRoundTrips() throws {
    // A connection written before `health` existed loads as healthy.
    let legacy = #"{"clientID":"cid","oauth":{"accessToken":"at"}}"#.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(CorveilConnection.self, from: legacy)
    #expect(decoded.health == CorveilConnectionHealth())
    #expect(!decoded.health.needsReconnect)

    // And a populated health round-trips.
    let now = Date(timeIntervalSince1970: 1_500_000)
    let connection = CorveilConnection(
        clientID: "cid",
        oauth: CorveilOAuthTokens(accessToken: "at"),
        health: CorveilConnectionHealth(lastRefreshAt: now, lastRefreshError: "boom", needsReconnect: true))
    let reencoded = try JSONDecoder().decode(
        CorveilConnection.self, from: try JSONEncoder().encode(connection))
    #expect(reencoded == connection)
}

// MARK: - Org-derived gateway (corveil/crow#1123)

@Test func corveilDerivedGatewayBuildsFromBaseURLAndOrgSecret() throws {
    let conn = CorveilConnection(
        baseURL: "https://gw.corveil.example",
        clientID: "cid",
        orgKeys: [CorveilOrgKey(orgID: "org-1", orgName: "Acme", keyID: "k1", keyPrefix: "sk-citadel-Ab")],
        orgKeySecrets: ["org-1": "sk-citadel-AbCdEf"],
        oauth: CorveilOAuthTokens(accessToken: "at"))

    let gateway = try #require(conn.derivedGateway(orgID: "org-1"))
    #expect(gateway.baseURL == "https://gw.corveil.example")
    #expect(gateway.customHeaders == [CorveilConnection.gatewayAPIKeyHeader: "sk-citadel-AbCdEf"])
    // The derived gateway satisfies WorkspaceGateway's both-or-neither invariant, so
    // it round-trips through the decoder unchanged (a half-filled block would throw).
    let roundTripped = try JSONDecoder().decode(
        WorkspaceGateway.self, from: try JSONEncoder().encode(gateway))
    #expect(roundTripped == gateway)
}

@Test func corveilDerivedGatewayIsNilWithoutSecretOrBaseURL() {
    // No stored secret for the org (metadata present, secret stripped) → nil.
    let noSecret = CorveilConnection(
        baseURL: "https://gw.corveil.example",
        clientID: "cid",
        orgKeys: [CorveilOrgKey(orgID: "org-1")],
        orgKeySecrets: ["org-1": ""])
    #expect(noSecret.derivedGateway(orgID: "org-1") == nil)
    // Unknown org → nil.
    #expect(noSecret.derivedGateway(orgID: "org-x") == nil)
    // A blank base URL can't authenticate a gateway → nil even with a secret.
    let noBase = CorveilConnection(
        baseURL: "   ", clientID: "cid", orgKeySecrets: ["org-1": "sk-citadel-AbCdEf"])
    #expect(noBase.derivedGateway(orgID: "org-1") == nil)
}

// MARK: - Key-rotation propagation (corveil/crow#1124)

@Test func gatewayRewritesCorveilKeyByValue() {
    let key = CorveilConnection.gatewayAPIKeyHeader
    let gateway = WorkspaceGateway(
        baseURL: "https://gw.corveil.example", customHeaders: [key: "sk-citadel-old"])

    let rotated = gateway.rewritingGatewayKey(from: "sk-citadel-old", to: "sk-citadel-new")
    #expect(rotated.customHeaders == [key: "sk-citadel-new"])
    #expect(rotated.baseURL == gateway.baseURL)

    // A gateway that doesn't carry the old value is returned unchanged (a manual
    // gateway on a different key, or one already rotated).
    let unrelated = WorkspaceGateway(baseURL: "https://other", customHeaders: [key: "sk-citadel-keep"])
    #expect(unrelated.rewritingGatewayKey(from: "sk-citadel-old", to: "sk-citadel-new") == unrelated)

    // Blank or unchanged old secret is a no-op — never rewrites an unrelated blank.
    let blank = WorkspaceGateway(baseURL: "https://gw", customHeaders: ["X-Other": ""])
    #expect(blank.rewritingGatewayKey(from: "", to: "sk-citadel-new") == blank)
    #expect(gateway.rewritingGatewayKey(from: "sk-citadel-old", to: "sk-citadel-old") == gateway)
}

@Test func gatewayRewritesCorveilKeyUnderAnyHeaderName() {
    // The secret is matched by value, so a manual gateway that stored the same key
    // under a differently-named header still rotates (mirrors LogSyncCollector's
    // multi-name credential lookup).
    let gateway = WorkspaceGateway(
        baseURL: "https://gw", customHeaders: ["Authorization": "sk-citadel-old"])
    let rotated = gateway.rewritingGatewayKey(from: "sk-citadel-old", to: "sk-citadel-new")
    #expect(rotated.customHeaders == ["Authorization": "sk-citadel-new"])
}

@Test func propagateCorveilKeyRotationRewritesManagerAndWorkspaceGateways() {
    let key = CorveilConnection.gatewayAPIKeyHeader
    var config = AppConfig()
    config.managerGateway = WorkspaceGateway(
        baseURL: "https://gw", customHeaders: [key: "sk-citadel-old"])
    var boundWorkspace = WorkspaceInfo(name: "bound")
    boundWorkspace.gateway = WorkspaceGateway(baseURL: "https://gw", customHeaders: [key: "sk-citadel-old"])
    var otherOrgWorkspace = WorkspaceInfo(name: "other")
    otherOrgWorkspace.gateway = WorkspaceGateway(baseURL: "https://gw", customHeaders: [key: "sk-citadel-other"])
    let noGateway = WorkspaceInfo(name: "none")
    config.workspaces = [boundWorkspace, otherOrgWorkspace, noGateway]

    config.propagateCorveilKeyRotation(from: "sk-citadel-old", to: "sk-citadel-new")

    #expect(config.managerGateway?.customHeaders == [key: "sk-citadel-new"])
    #expect(config.workspaces[0].gateway?.customHeaders == [key: "sk-citadel-new"])
    // A workspace bound to a DIFFERENT org's key is untouched.
    #expect(config.workspaces[1].gateway?.customHeaders == [key: "sk-citadel-other"])
    // A workspace with no gateway stays nil (no crash, no spurious gateway).
    #expect(config.workspaces[2].gateway == nil)
}

@Test func propagateCorveilKeyRotationIsNoOpForFirstMint() {
    let key = CorveilConnection.gatewayAPIKeyHeader
    var config = AppConfig()
    config.managerGateway = WorkspaceGateway(baseURL: "https://gw", customHeaders: [key: "sk-citadel-keep"])
    let before = config
    // A first mint has no prior secret — a blank `from` must change nothing.
    config.propagateCorveilKeyRotation(from: "", to: "sk-citadel-new")
    #expect(config == before)
}

// MARK: - chatView (experimental web Chat view toggle)

@Test func chatViewIsOffByDefaultAndForOldConfigs() throws {
    #expect(AppConfig().chatView.enabled == false)
    // A config.json written before the block existed decodes as off.
    let old = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"sidebar":{"hideSessionDetails":true}}"#.utf8))
    #expect(old.chatView.enabled == false)
    // A present-but-empty block must not fail the whole decode (CROW-814).
    let partial = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"chatView":{}}"#.utf8))
    #expect(partial.chatView.enabled == false)
}

@Test func chatViewRoundTrips() throws {
    var config = AppConfig()
    config.chatView.enabled = true
    let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
    #expect(decoded.chatView.enabled == true)
}

// MARK: - sdkRuntime (the SDK runtime flag, #1614)

@Test func sdkRuntimeIsOffByDefaultAndForOldConfigs() throws {
    #expect(AppConfig().sdkRuntime == SDKRuntimeSettings(enabled: false, byKind: [:]))
    // A config.json written before the block existed decodes as off.
    let old = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"chatView":{"enabled":true}}"#.utf8))
    #expect(old.sdkRuntime.enabled == false)
    #expect(old.sdkRuntime.byKind.isEmpty)
    // A present-but-empty block must not fail the whole decode.
    let partial = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"sdkRuntime":{}}"#.utf8))
    #expect(partial.sdkRuntime == SDKRuntimeSettings())
}

/// A hand-edited block must never fail the load: unknown kinds, unknown runtime
/// strings and wrong-typed values are dropped or read as the defaults, and the
/// rest of the config still decodes.
@Test func sdkRuntimeToleratesUnknownKeysAndValues() throws {
    let json = #"""
    {
      "sidebar": {"hideSessionDetails": true},
      "sdkRuntime": {
        "enabled": true,
        "byKind": {"work": "sdk", "review": "rocket", "deploy": "sdk", "job": 7, "manager": "terminal"},
        "futureField": {"x": 1}
      }
    }
    """#
    let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
    #expect(config.sdkRuntime.enabled == true)
    #expect(config.sdkRuntime.byKind == ["work": .sdk, "manager": .terminal])
    #expect(config.sidebar.hideSessionDetails == true)

    for block in [
        #"{"sdkRuntime": true}"#,
        #"{"sdkRuntime": {"enabled": "yes", "byKind": ["work"]}}"#,
        #"{"sdkRuntime": {"enabled": null, "byKind": null}}"#,
    ] {
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(block.utf8))
        #expect(decoded.sdkRuntime == SDKRuntimeSettings(), "\(block)")
    }
}

@Test func sdkRuntimeRoundTrips() throws {
    var config = AppConfig()
    config.sdkRuntime = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.sdkRuntime == config.sdkRuntime)
    // Encoded as an object keyed by session kind, with raw-value runtimes.
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let block = try #require(object["sdkRuntime"] as? [String: Any])
    #expect(block["enabled"] as? Bool == true)
    #expect(block["byKind"] as? [String: String] == ["work": "sdk"])
}

/// `continueAfterRestart` (#1625) is on by default, for old configs, and for
/// a wrong-typed value; an explicit false survives a round trip.
@Test func sdkRuntimeContinueAfterRestartDefaultsOnAndRoundTrips() throws {
    #expect(SDKRuntimeSettings().continueAfterRestart == true)
    for block in [
        #"{"sdkRuntime": {"enabled": true}}"#,
        #"{"sdkRuntime": {"continueAfterRestart": "no"}}"#,
        #"{"sdkRuntime": {"continueAfterRestart": null}}"#,
    ] {
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(block.utf8))
        #expect(decoded.sdkRuntime.continueAfterRestart == true, "\(block)")
    }
    var config = AppConfig()
    config.sdkRuntime.continueAfterRestart = false
    let data = try JSONEncoder().encode(config)
    #expect(try JSONDecoder().decode(AppConfig.self, from: data).sdkRuntime.continueAfterRestart == false)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let block = try #require(object["sdkRuntime"] as? [String: Any])
    #expect(block["continueAfterRestart"] as? Bool == false)
}

/// `promptSuggestions` (#1734) is on by default, for old configs, and for a
/// wrong-typed value; an explicit false survives a round trip.
@Test func sdkRuntimePromptSuggestionsDefaultsOnAndRoundTrips() throws {
    #expect(SDKRuntimeSettings().promptSuggestions == true)
    for block in [
        #"{"sdkRuntime": {"enabled": true}}"#,
        #"{"sdkRuntime": {"promptSuggestions": "no"}}"#,
        #"{"sdkRuntime": {"promptSuggestions": null}}"#,
    ] {
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(block.utf8))
        #expect(decoded.sdkRuntime.promptSuggestions == true, "\(block)")
    }
    var config = AppConfig()
    config.sdkRuntime.promptSuggestions = false
    let data = try JSONEncoder().encode(config)
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.sdkRuntime.promptSuggestions == false)
    // Independent of `continueAfterRestart`.
    #expect(decoded.sdkRuntime.continueAfterRestart == true)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let block = try #require(object["sdkRuntime"] as? [String: Any])
    #expect(block["promptSuggestions"] as? Bool == false)
}

/// Running OpenCode without asking (crow#2039) is off by default, for old
/// configs, and for a wrong-typed value: a damaged setting never turns it on.
/// Each of the two survives a round trip on its own.
@Test func sdkRuntimeOpenCodeWithoutAskingDefaultsOffAndRoundTrips() throws {
    #expect(!SDKRuntimeSettings().openCodeJobsWithoutAsking)
    #expect(!SDKRuntimeSettings().openCodeManagersWithoutAsking)
    for value in ["\"true\"", "1", "null", "{}", "[true]"] {
        let block = #"{"sdkRuntime": {"enabled": true, "openCodeJobsWithoutAsking": \#(value), "openCodeManagersWithoutAsking": \#(value)}}"#
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(block.utf8))
        #expect(decoded.sdkRuntime == SDKRuntimeSettings(enabled: true), "\(block)")
    }
    for settings in [
        SDKRuntimeSettings(openCodeJobsWithoutAsking: true),
        SDKRuntimeSettings(openCodeManagersWithoutAsking: true),
    ] {
        var config = AppConfig()
        config.sdkRuntime = settings
        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded.sdkRuntime == settings)
    }
}

/// Only OpenCode's jobs and Managers can run without asking, each by its own
/// setting. A review and a work session never do, and the auto permission
/// settings have no say (crow#2039).
@Test func sdkRuntimeRunsWithoutAskingOnlyWhatTheOperatorChose() {
    let kinds: [SessionKind] = [.work, .review, .job, .manager]
    func unasked(_ settings: SDKRuntimeSettings, _ agent: AgentKind) -> [SessionKind] {
        kinds.filter { settings.runsWithoutAsking(agent: agent, kind: $0) }
    }
    let both = SDKRuntimeSettings(openCodeJobsWithoutAsking: true, openCodeManagersWithoutAsking: true)
    #expect(unasked(SDKRuntimeSettings(enabled: true), .openCode) == [])
    #expect(unasked(SDKRuntimeSettings(openCodeJobsWithoutAsking: true), .openCode) == [.job])
    #expect(unasked(SDKRuntimeSettings(openCodeManagersWithoutAsking: true), .openCode) == [.manager])
    #expect(unasked(both, .openCode) == [.job, .manager])
    #expect(unasked(both, .claudeCode) == [])
    #expect(unasked(both, .codex) == [])

    // A terminal Manager's own setting is on by default, and isn't the choice.
    let config = AppConfig()
    #expect(config.managerAutoPermissionMode)
    #expect(!config.sdkRuntime.runsWithoutAsking(agent: .openCode, kind: .manager))
}

/// Layer one gates layer two: while the flag is off every kind is a terminal,
/// whatever `byKind` says, and `work`, `review` (#1635), `job` (#1633) and
/// `manager` (crow#1634) can resolve to the SDK in this release.
@Test func sdkRuntimeResolvesPerKind() {
    var settings = SDKRuntimeSettings(
        enabled: false, byKind: ["work": .sdk, "review": .sdk, "job": .sdk, "manager": .sdk])
    for kind in SessionKind.allCases { #expect(settings.runtime(for: kind) == .terminal) }

    settings.enabled = true
    #expect(settings.runtime(for: .work) == .sdk)
    #expect(settings.runtime(for: .review) == .sdk)
    #expect(settings.runtime(for: .job) == .sdk)
    #expect(settings.runtime(for: .manager) == .sdk)

    settings.byKind = [:]
    #expect(settings.runtime(for: .work) == .terminal, "an absent kind is a terminal")
    #expect(settings.runtime(for: .review) == .terminal, "an absent kind is a terminal")
    #expect(settings.runtime(for: .job) == .terminal)
    #expect(settings.runtime(for: .manager) == .terminal)
    #expect(SDKRuntimeSettings.supportedKinds == [.work, .review, .job, .manager])
}

/// A new session's runtime (#1622): an explicit choice wins, an explicit `sdk`
/// the session can't use is refused, and the config default never fails a
/// create — it falls back to a terminal for any agent the SDK doesn't run
/// for that kind (Claude Code, Codex and OpenCode everywhere, crow#1872,
/// crow#1875 and crow#2039; the last two on a host that can start them).
@Test func sdkRuntimeResolvesANewSessionsRuntime() throws {
    let on = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
    let off = SDKRuntimeSettings(enabled: false, byKind: ["work": .sdk])
    let codex = AgentKind(rawValue: "codex")
    let cursor = AgentKind(rawValue: "cursor")

    // No choice: the config default, for Claude Code and a Codex work session
    // on a host that can start Codex (crow#1872 review).
    #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: .claudeCode) == .sdk)
    #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: codex, host: codexHost()) == .sdk)
    #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: cursor) == .terminal)
    #expect(try off.newSessionRuntime(requested: nil, kind: .work, agent: .claudeCode) == .terminal)
    #expect(try off.newSessionRuntime(requested: nil, kind: .work, agent: codex) == .terminal)
    #expect(try SDKRuntimeSettings(enabled: true).newSessionRuntime(
        requested: nil, kind: .work, agent: .claudeCode) == .terminal)
    // Managers take `byKind.manager` (crow#1634); this config names only work.
    #expect(try on.newSessionRuntime(requested: nil, kind: .manager, agent: .claudeCode) == .terminal)
    let managersOn = SDKRuntimeSettings(enabled: true, byKind: ["manager": .sdk])
    #expect(try managersOn.newSessionRuntime(requested: nil, kind: .manager, agent: .claudeCode) == .sdk)
    // A Codex Manager too (crow#1875), on a host that can start Codex.
    #expect(try managersOn.newSessionRuntime(requested: nil, kind: .manager, agent: codex, host: codexHost()) == .sdk)
    #expect(try managersOn.newSessionRuntime(requested: nil, kind: .manager, agent: codex) == .terminal)

    // An explicit terminal always wins, even over an SDK default.
    #expect(try on.newSessionRuntime(requested: .terminal, kind: .work, agent: .claudeCode) == .terminal)
    #expect(try off.newSessionRuntime(requested: .terminal, kind: .work, agent: codex) == .terminal)

    // An explicit sdk: allowed, or refused with the reason.
    #expect(try on.newSessionRuntime(requested: .sdk, kind: .work, agent: .claudeCode) == .sdk)
    #expect(throws: SDKRuntimeSettings.Refusal.flagOff) {
        try off.newSessionRuntime(requested: .sdk, kind: .work, agent: .claudeCode)
    }
    #expect(try on.newSessionRuntime(requested: .sdk, kind: .work, agent: codex, host: codexHost()) == .sdk)
    #expect(throws: SDKRuntimeSettings.Refusal.flagOff) {
        try off.newSessionRuntime(requested: .sdk, kind: .work, agent: codex)
    }
    #expect(throws: SDKRuntimeSettings.Refusal.unsupportedAgent(cursor)) {
        try on.newSessionRuntime(requested: .sdk, kind: .work, agent: cursor)
    }
    // Codex's Managers, jobs and reviews run on the SDK too (crow#1875),
    // held to the same host check as its work sessions.
    for kind in [SessionKind.manager, .job, .review] {
        #expect(try on.newSessionRuntime(requested: .sdk, kind: kind, agent: codex, host: codexHost()) == .sdk)
        #expect(throws: SDKRuntimeSettings.Refusal.hostCantStart(.codex, problems: [])) {
            try on.newSessionRuntime(requested: .sdk, kind: kind, agent: codex)
        }
    }
    #expect(try on.newSessionRuntime(requested: .sdk, kind: .manager, agent: .claudeCode) == .sdk)
    // Reviews run on the SDK too (#1635).
    #expect(try on.newSessionRuntime(requested: .sdk, kind: .review, agent: .claudeCode) == .sdk)
    // Explicit sdk doesn't need the per-kind default to be sdk.
    #expect(try SDKRuntimeSettings(enabled: true).newSessionRuntime(
        requested: .sdk, kind: .work, agent: .claudeCode) == .sdk)

    #expect(SDKRuntimeSettings.Refusal.flagOff.localizedDescription
        == "The SDK runtime is off: crow agents set --sdk-runtime true")
    #expect(SDKRuntimeSettings.Refusal.unsupportedAgent(cursor).localizedDescription
        == "The SDK runtime runs Claude Code, Codex, OpenCode, Grok Build and Antigravity only; this session's agent is cursor.")
    #expect(SDKRuntimeSettings.Refusal.unsupportedAgentKind(codex, .review).localizedDescription
        == "The SDK runtime runs codex for job, manager, review, work only in this release, not review sessions.")
    // Grok Build runs work sessions only (crow#2042).
    #expect(SDKRuntimeSettings.Refusal.unsupportedAgentKind(.grok, .review).localizedDescription
        == "The SDK runtime runs grok for work sessions only in this release, not review sessions.")
    // And so does Antigravity (crow#2044).
    #expect(SDKRuntimeSettings.Refusal.unsupportedAgentKind(.antigravity, .review).localizedDescription
        == "The SDK runtime runs antigravity for work sessions only in this release, not review sessions.")
}

/// crow#1875 review round 3: the log line for a default the host check holds
/// back. Only a default that names the SDK, for an agent the check holds
/// back, on a host that can't start it, has one.
@Test func sdkRuntimeSaysWhyAHeldBackDefaultGetsATerminal() {
    let codex = AgentKind(rawValue: "codex")
    let on = SDKRuntimeSettings(enabled: true, byKind: ["manager": .sdk, "review": .terminal])
    #expect(on.heldBackDefaultReason(kind: .manager, agent: codex, host: nil)
        == "the SDK runtime can't start codex on this host (Crow hasn't checked its host), so it gets a terminal")
    let tooOld = AgentRuntimeHost.checkCodex(path: "/opt/codex", output: "codex-cli 0.166.0\n")
    let why = on.heldBackDefaultReason(kind: .manager, agent: codex, host: codexHost(codex: tooOld))
    #expect(why?.hasPrefix("the SDK runtime can't start codex on this host (") == true)
    #expect(why?.contains("Crow hasn't checked") == false, "names the check's own reason")
    #expect(on.heldBackDefaultReason(kind: .manager, agent: codex, host: codexHost()) == nil)
    #expect(on.heldBackDefaultReason(kind: .manager, agent: .claudeCode, host: nil) == nil)
    #expect(on.heldBackDefaultReason(kind: .review, agent: codex, host: nil) == nil, "the default is a terminal")
    #expect(SDKRuntimeSettings(enabled: false, byKind: ["manager": .sdk])
        .heldBackDefaultReason(kind: .manager, agent: codex, host: nil) == nil)
}

/// The one predicate the create paths, the supervisor and `setup.sh` share
/// (crow#1872): Claude Code, Codex and OpenCode for every SDK kind.
@Test func sdkRuntimeSupportsItsAgentsEverywhere() {
    for kind in SDKRuntimeSettings.supportedKinds {
        for agent in [AgentKind.claudeCode, .codex, .openCode] {
            #expect(SDKRuntimeSettings.supports(agent: agent, kind: kind))
            #expect(SDKRuntimeSettings.refusal(agent: agent, kind: kind) == nil)
        }
    }
    for raw in ["cursor", "muse"] {
        let agent = AgentKind(rawValue: raw)
        #expect(!SDKRuntimeSettings.supports(agent: agent, kind: .work))
        #expect(SDKRuntimeSettings.refusal(agent: agent, kind: .work) == .unsupportedAgent(agent))
        #expect(AgentRuntimeHarness(agent: agent) == nil)
    }
    #expect(AgentRuntimeHarness(agent: .claudeCode) == .claude)
    #expect(AgentRuntimeHarness(agent: .codex) == .codex)
    #expect(AgentRuntimeHarness(agent: .openCode) == .opencode)
    #expect(AgentRuntimeHarness(agent: .grok) == .grok)
    #expect(AgentRuntimeHarness(agent: .antigravity) == .antigravity)
}

/// crow#2042: Grok Build runs work sessions on the SDK, where this host can
/// start it, and nothing else. Every other kind stays in a terminal by
/// default, and an explicit `sdk` for it is refused with the reason.
@Test func sdkRuntimeRunsGrokForWorkSessionsOnly() throws {
    let kinds = Dictionary(uniqueKeysWithValues: SDKRuntimeSettings.supportedKinds.map { ($0.rawValue, AgentRuntime.sdk) })
    let on = SDKRuntimeSettings(enabled: true, byKind: kinds)
    let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
    func host(_ grok: AgentRuntimeComponentStatus, runs: [String]? = ["claude", "grok"]) -> AgentRuntimeStatus {
        AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: runs),
            node: ok, claude: ok, grok: grok)
    }
    #expect(SDKRuntimeSettings.needsHostCheck(agent: .grok))
    #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: .grok, host: host(ok)) == .sdk)
    #expect(try on.newSessionRuntime(requested: .sdk, kind: .work, agent: .grok, host: host(ok)) == .sdk)
    #expect(throws: SDKRuntimeSettings.Refusal.flagOff) {
        try SDKRuntimeSettings(enabled: false).newSessionRuntime(
            requested: .sdk, kind: .work, agent: .grok, host: host(ok))
    }
    for kind in SDKRuntimeSettings.supportedKinds where kind != .work {
        #expect(!SDKRuntimeSettings.supports(agent: .grok, kind: kind))
        #expect(try on.newSessionRuntime(requested: nil, kind: kind, agent: .grok, host: host(ok)) == .terminal)
        #expect(throws: SDKRuntimeSettings.Refusal.unsupportedAgentKind(.grok, kind)) {
            try on.newSessionRuntime(requested: .sdk, kind: kind, agent: .grok, host: host(ok))
        }
    }

    // A Grok below its floor, a runner that doesn't start it, and no check yet.
    let old = AgentRuntimeHost.checkGrok(path: "/opt/grok", output: "grok 1.0.98 (abc)\n")
    let held: [(AgentRuntimeStatus?, String)] = [
        (host(old), "Grok Build 1.0.98 is older than 1.0.122"),
        (host(ok, runs: ["claude"]), "This Crow's SDK runtime runner can't start grok"),
        (nil, "this Crow hasn't checked its host yet"),
    ]
    for (status, why) in held {
        #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: .grok, host: status) == .terminal)
        let refusal = #expect(throws: SDKRuntimeSettings.Refusal.self) {
            try on.newSessionRuntime(requested: .sdk, kind: .work, agent: .grok, host: status)
        }
        let words = refusal?.localizedDescription ?? ""
        #expect(words.hasPrefix("The SDK runtime can't start grok here: "), "\(words)")
        #expect(words.contains(why), "\(words)")
    }
}

/// crow#2044: Antigravity runs work sessions on the SDK, where this host can
/// start it, and nothing else. Every other kind stays in a terminal by
/// default, and an explicit `sdk` for it is refused with the reason.
@Test func sdkRuntimeRunsAntigravityForWorkSessionsOnly() throws {
    let kinds = Dictionary(uniqueKeysWithValues: SDKRuntimeSettings.supportedKinds.map { ($0.rawValue, AgentRuntime.sdk) })
    let on = SDKRuntimeSettings(enabled: true, byKind: kinds)
    let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
    func host(_ antigravity: AgentRuntimeComponentStatus, runs: [String]? = ["claude", "antigravity"]) -> AgentRuntimeStatus {
        AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: runs),
            node: ok, claude: ok, antigravity: antigravity)
    }
    #expect(SDKRuntimeSettings.needsHostCheck(agent: .antigravity))
    #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: .antigravity, host: host(ok)) == .sdk)
    #expect(try on.newSessionRuntime(requested: .sdk, kind: .work, agent: .antigravity, host: host(ok)) == .sdk)
    #expect(throws: SDKRuntimeSettings.Refusal.flagOff) {
        try SDKRuntimeSettings(enabled: false).newSessionRuntime(
            requested: .sdk, kind: .work, agent: .antigravity, host: host(ok))
    }
    for kind in SDKRuntimeSettings.supportedKinds where kind != .work {
        #expect(!SDKRuntimeSettings.supports(agent: .antigravity, kind: kind))
        #expect(try on.newSessionRuntime(requested: nil, kind: kind, agent: .antigravity, host: host(ok)) == .terminal)
        #expect(throws: SDKRuntimeSettings.Refusal.unsupportedAgentKind(.antigravity, kind)) {
            try on.newSessionRuntime(requested: .sdk, kind: kind, agent: .antigravity, host: host(ok))
        }
    }

    // An `agy` below its floor, a runner that doesn't start it, and no check yet.
    let old = AgentRuntimeHost.checkAntigravity(path: "/opt/agy", output: "1.6.0\n")
    let held: [(AgentRuntimeStatus?, String)] = [
        (host(old), "Antigravity 1.6.0 is older than 1.6.1"),
        (host(ok, runs: ["claude"]), "This Crow's SDK runtime runner can't start antigravity"),
        (nil, "this Crow hasn't checked its host yet"),
    ]
    for (status, why) in held {
        #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: .antigravity, host: status) == .terminal)
        let refusal = #expect(throws: SDKRuntimeSettings.Refusal.self) {
            try on.newSessionRuntime(requested: .sdk, kind: .work, agent: .antigravity, host: status)
        }
        let words = refusal?.localizedDescription ?? ""
        #expect(words.hasPrefix("The SDK runtime can't start antigravity here: "), "\(words)")
        #expect(words.contains(why), "\(words)")
    }
}

/// crow#2037 and crow#2039: OpenCode runs every SDK kind where this host can
/// start it. Where it can't, the default keeps the session in a terminal, and
/// an explicit `sdk` is refused with the reason.
@Test func sdkRuntimeRunsOpenCodeWhereTheHostStartsIt() throws {
    let kinds = Dictionary(uniqueKeysWithValues: SDKRuntimeSettings.supportedKinds.map { ($0.rawValue, AgentRuntime.sdk) })
    let on = SDKRuntimeSettings(enabled: true, byKind: kinds)
    let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
    func host(_ opencode: AgentRuntimeComponentStatus, runs: [String]? = ["claude", "codex", "opencode"]) -> AgentRuntimeStatus {
        AgentRuntimeStatus(
            bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: runs),
            node: ok, claude: ok, opencode: opencode)
    }
    #expect(SDKRuntimeSettings.needsHostCheck(agent: .openCode))
    #expect(throws: SDKRuntimeSettings.Refusal.flagOff) {
        try SDKRuntimeSettings(enabled: false).newSessionRuntime(
            requested: .sdk, kind: .work, agent: .openCode, host: host(ok))
    }

    for kind in SDKRuntimeSettings.supportedKinds {
        #expect(try on.newSessionRuntime(requested: nil, kind: kind, agent: .openCode, host: host(ok)) == .sdk)
        #expect(try on.newSessionRuntime(requested: .sdk, kind: kind, agent: .openCode, host: host(ok)) == .sdk)
        // Each kind follows its own setting.
        #expect(try SDKRuntimeSettings(enabled: true).newSessionRuntime(
            requested: nil, kind: kind, agent: .openCode, host: host(ok)) == .terminal)
    }

    // OpenCode 1, a runner that doesn't start OpenCode, and no check yet.
    let old = AgentRuntimeHost.checkOpencode(path: "/opt/opencode", output: "1.1.29\n")
    let held: [(AgentRuntimeStatus?, String)] = [
        (host(old), "OpenCode 1.1.29 is older than 2.6.7"),
        (host(ok, runs: ["claude", "codex"]), "This Crow's SDK runtime runner can't start opencode"),
        (nil, "this Crow hasn't checked its host yet"),
    ]
    for (status, why) in held {
        for kind in SDKRuntimeSettings.supportedKinds {
            #expect(try on.newSessionRuntime(requested: nil, kind: kind, agent: .openCode, host: status) == .terminal)
        }
        let refusal = #expect(throws: SDKRuntimeSettings.Refusal.self) {
            try on.newSessionRuntime(requested: .sdk, kind: .review, agent: .openCode, host: status)
        }
        let words = refusal?.localizedDescription ?? ""
        #expect(words.hasPrefix("The SDK runtime can't start opencode here: "), "\(words)")
        #expect(words.contains(why), "\(words)")
    }
}

/// A host check for ``SDKRuntimeSettings/newSessionRuntime(requested:kind:agent:host:)``:
/// Node and Claude Code pass; `codex` and the runner's harness list as given.
private func codexHost(
    codex: AgentRuntimeComponentStatus = AgentRuntimeComponentStatus(found: true, version: "0.171.0", ok: true),
    runs: [String]? = ["claude", "codex"]
) -> AgentRuntimeStatus {
    let ok = AgentRuntimeComponentStatus(found: true, version: "1", ok: true)
    return AgentRuntimeStatus(
        bundle: AgentRuntimeBundleStatus(present: true, protocolVersion: 1, harnesses: runs),
        node: ok, claude: ok, codex: codex)
}

/// crow#1872 review: a Codex work session takes the SDK default, or an
/// explicit `sdk`, only when this host can start Codex on the SDK: the
/// runner starts it and the host's `codex` passes. Otherwise the default
/// keeps it in a terminal, and an explicit `sdk` is refused, with the host
/// check's reason, before anything is created. Claude Code isn't held back.
@Test func sdkRuntimeWaitsForAHostThatStartsCodex() throws {
    let on = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
    let tooOld = AgentRuntimeHost.checkCodex(path: "/opt/codex", output: "codex-cli 0.166.0\n")
    let runnerProblem = "This Crow's SDK runtime runner can't start codex (it runs claude)."

    #expect(SDKRuntimeSettings.needsHostCheck(agent: .codex))
    #expect(!SDKRuntimeSettings.needsHostCheck(agent: .claudeCode))
    #expect(!SDKRuntimeSettings.needsHostCheck(agent: .cursor))

    // A host that starts Codex: the default and an explicit sdk.
    #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: .codex, host: codexHost()) == .sdk)
    #expect(try on.newSessionRuntime(requested: .sdk, kind: .work, agent: .codex, host: codexHost()) == .sdk)

    // A runner that starts Claude only, a Codex below the floor, or no
    // check at all: the default stays in a terminal, an explicit sdk is refused.
    let blocked: [(AgentRuntimeStatus?, [String])] = [
        (codexHost(runs: nil), [runnerProblem]),
        (codexHost(runs: ["claude"]), [runnerProblem]),
        (codexHost(codex: tooOld), [try #require(tooOld.problem)]),
        (nil, []),
    ]
    for (host, problems) in blocked {
        #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: .codex, host: host) == .terminal)
        #expect(throws: SDKRuntimeSettings.Refusal.hostCantStart(.codex, problems: problems)) {
            try on.newSessionRuntime(requested: .sdk, kind: .work, agent: .codex, host: host)
        }
        #expect(try on.newSessionRuntime(requested: .terminal, kind: .work, agent: .codex, host: host) == .terminal)
        // Claude Code isn't held back by the host check.
        #expect(try on.newSessionRuntime(requested: nil, kind: .work, agent: .claudeCode, host: host) == .sdk)
    }

    #expect(SDKRuntimeSettings.Refusal.hostCantStart(.codex, problems: [runnerProblem]).localizedDescription
        == "The SDK runtime can't start codex here: This Crow's SDK runtime runner can't start codex (it runs claude). "
            + "Create the session with --runtime terminal.")
    #expect(SDKRuntimeSettings.Refusal.hostCantStart(.codex, problems: []).localizedDescription
        == "The SDK runtime can't start codex here: this Crow hasn't checked its host yet. "
            + "Create the session with --runtime terminal.")
    // The other refusals still come first.
    #expect(throws: SDKRuntimeSettings.Refusal.flagOff) {
        try SDKRuntimeSettings().newSessionRuntime(requested: .sdk, kind: .work, agent: .codex, host: nil)
    }
    #expect(throws: SDKRuntimeSettings.Refusal.unsupportedAgent(.cursor)) {
        try SDKRuntimeSettings(enabled: true).newSessionRuntime(requested: .sdk, kind: .review, agent: .cursor, host: nil)
    }
}

/// A review's runtime (#1635) resolves like a work session's, from
/// `byKind.review`: an explicit choice wins, an explicit `sdk` the review
/// can't use is refused, and the default never fails a kickoff.
@Test func sdkRuntimeResolvesAReviewsRuntime() throws {
    let on = SDKRuntimeSettings(enabled: true, byKind: ["review": .sdk])
    let workOnly = SDKRuntimeSettings(enabled: true, byKind: ["work": .sdk])
    let off = SDKRuntimeSettings(enabled: false, byKind: ["review": .sdk])
    let cursor = AgentKind(rawValue: "cursor")

    #expect(try on.newSessionRuntime(requested: nil, kind: .review, agent: .claudeCode) == .sdk)
    #expect(try workOnly.newSessionRuntime(requested: nil, kind: .review, agent: .claudeCode) == .terminal,
            "the work default isn't the review default")
    #expect(try off.newSessionRuntime(requested: nil, kind: .review, agent: .claudeCode) == .terminal)
    #expect(try on.newSessionRuntime(requested: nil, kind: .review, agent: cursor) == .terminal)
    #expect(try on.newSessionRuntime(requested: .terminal, kind: .review, agent: .claudeCode) == .terminal)
    #expect(try workOnly.newSessionRuntime(requested: .sdk, kind: .review, agent: .claudeCode) == .sdk)
    #expect(throws: SDKRuntimeSettings.Refusal.flagOff) {
        try off.newSessionRuntime(requested: .sdk, kind: .review, agent: .claudeCode)
    }
    #expect(throws: SDKRuntimeSettings.Refusal.unsupportedAgent(cursor)) {
        try on.newSessionRuntime(requested: .sdk, kind: .review, agent: cursor)
    }
}

/// The SDK runtime flag is its own setting: turning it on leaves the Chat view
/// alone, and the other way round.
@Test func sdkRuntimeIsIndependentOfChatView() throws {
    let json = #"{"chatView": {"enabled": true}, "sdkRuntime": {"enabled": false}}"#
    let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
    #expect(config.chatView.enabled == true)
    #expect(config.sdkRuntime.enabled == false)
}

@Test func agentRuntimeDecodesUnknownValuesAsTerminal() throws {
    struct Box: Decodable { let runtime: AgentRuntime }
    for (raw, expected) in [
        (#"{"runtime":"sdk"}"#, AgentRuntime.sdk),
        (#"{"runtime":"terminal"}"#, .terminal),
        (#"{"runtime":"rocket"}"#, .terminal),
        (#"{"runtime":"SDK"}"#, .terminal),
        (#"{"runtime":3}"#, .terminal),
    ] {
        #expect(try JSONDecoder().decode(Box.self, from: Data(raw.utf8)).runtime == expected, "\(raw)")
    }
    #expect(try String(data: JSONEncoder().encode([AgentRuntime.sdk]), encoding: .utf8) == #"["sdk"]"#)
}

// MARK: - sidebar.brandmarkColor (CROW-1469)

@Test func brandmarkColorDefaultsToGold() throws {
    #expect(AppConfig().sidebar.brandmarkColor == .gold)
    #expect(BrandmarkColor.default == .gold)
    // A config written before the key existed, an empty block, and no block at all.
    for json in [#"{"sidebar":{"hideSessionDetails":true}}"#, #"{"sidebar":{}}"#, "{}"] {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.sidebar.brandmarkColor == .gold, "\(json)")
    }
}

/// A hand-edited unknown or wrong-typed value is cosmetic: it falls back to gold
/// instead of failing the whole config decode (CROW-814). `ui set` rejects it
/// on write.
@Test func brandmarkColorUnknownValueFallsBackToGold() throws {
    for json in [#"{"sidebar":{"brandmarkColor":"purple","hideSessionDetails":true}}"#,
                 #"{"sidebar":{"brandmarkColor":7,"hideSessionDetails":true}}"#,
                 #"{"sidebar":{"brandmarkColor":null,"hideSessionDetails":true}}"#] {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.sidebar.brandmarkColor == .gold, "\(json)")
        #expect(config.sidebar.hideSessionDetails == true, "sibling key survives: \(json)")
    }
}

@Test func brandmarkColorRoundTripsPink() throws {
    var config = AppConfig()
    config.sidebar.brandmarkColor = .pink
    let data = try JSONEncoder().encode(config)
    #expect(String(decoding: data, as: UTF8.self).contains(#""brandmarkColor":"pink""#))
    let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    #expect(decoded.sidebar.brandmarkColor == .pink)
}

@Test func appConfigAttributionModelRoundTrip() throws {
    var config = AppConfig()
    config.attributionModel = false
    let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
    #expect(decoded.attributionModel == false)

    config.attributionModel = true
    let decoded2 = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
    #expect(decoded2.attributionModel == true)
}

/// CROW-1533: configs written before the flag existed get the model in footers.
@Test func appConfigAttributionModelDefaultsTrueWhenKeyMissing() throws {
    let json = #"{"workspaces": [], "attributionTrailers": false}"#.data(using: .utf8)!
    let config = try JSONDecoder().decode(AppConfig.self, from: json)
    #expect(config.attributionModel == true)
    #expect(config.attributionTrailers == false)
}

// MARK: - deterministicDispatch (a flag until crow#1988)

/// A config that still has the block reads like one without it, whatever the
/// block holds, and the next save drops it.
@Test func aLeftoverDeterministicDispatchBlockIsIgnored() throws {
    for json in [
        #"{"attributionModel":false,"deterministicDispatch":{"enabled":true}}"#,
        #"{"attributionModel":false,"deterministicDispatch":{"enabled":false}}"#,
        #"{"attributionModel":false,"deterministicDispatch":"yes"}"#,
    ] {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.attributionModel == false)
        let data = try JSONEncoder().encode(config)
        #expect(!String(decoding: data, as: UTF8.self).contains("deterministicDispatch"))
    }
}

// MARK: - sidebar.moveIdleToLater (crow#1987)

@Test func moveIdleToLaterIsOnUnlessTurnedOff() throws {
    #expect(AppConfig().sidebar.moveIdleToLater)
    for json in ["{}", #"{"sidebar":{"hideSessionDetails":true}}"#] {
        #expect(try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8)).sidebar.moveIdleToLater, "\(json)")
    }
    var config = AppConfig()
    config.sidebar.moveIdleToLater = false
    let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
    #expect(!decoded.sidebar.moveIdleToLater)
}
