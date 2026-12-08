import Foundation
import CrowCore

/// Manages the devRoot pointer and workspace config.
///
/// Storage is split across two locations:
/// - **App Support** (`~/Library/Application Support/crow/devroot`): a plain-text file
///   containing the path to the user's development root directory.
/// - **Dev Root** (`{devRoot}/.claude/config.json`): the full application config (workspaces,
///   defaults, notification preferences, sidebar settings).
///
/// All files are written with restrictive permissions (0o600 for files, 0o700 for directories)
/// because the config may contain host names and workspace layout details.
public final class ConfigStore: Sendable {
    /// Where the devRoot pointer lives: `~/Library/Application Support/crow/devroot`.
    ///
    /// Under a test process it is a per-process temp file instead (ADR 0012).
    /// Many engine paths call `loadDevRoot()` directly, e.g.
    /// `resolveCrowBinary(devRoot: ConfigStore.loadDevRoot())`, and any test
    /// that reached one used to retarget the operator's real
    /// `{devRoot}/.claude/bin/crow`, once into a link to itself (#1646). A test
    /// process now sees an unconfigured machine, the same as CI, and
    /// `saveDevRoot` can't overwrite the real pointer.
    static var devRootPointerPath: URL {
        if TestProcess.isRunning {
            return TestProcess.scratchDirectory("appsupport").appendingPathComponent("devroot")
        }
        return AppSupportDirectory.url.appendingPathComponent("devroot")
    }

    // MARK: - devRoot Pointer

    /// Read the devRoot path from ~/Library/Application Support/crow/devroot
    public static func loadDevRoot() -> String? {
        guard let data = try? Data(contentsOf: devRootPointerPath),
              let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            return nil
        }
        if !FileManager.default.fileExists(atPath: path) {
            CrowLog.info("[ConfigStore] devRoot path does not exist on disk: \(path)")
        }
        return path
    }

    /// Write the devRoot path.
    public static func saveDevRoot(_ path: String) throws {
        let pointer = devRootPointerPath
        let appSupportDir = pointer.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        // Restrict app support directory to owner-only access
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: appSupportDir.path)
        try path.write(to: pointer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: pointer.path)
    }

    // MARK: - App Config

    /// Location of the config this store reads and writes:
    /// `{devRoot}/.claude/config.json`.
    ///
    /// Exposed so callers that need to reason about the file itself — rather
    /// than its contents — don't rebuild the path by hand. `loadConfig` returns
    /// nil for both "absent" and "present but undecodable", so a writer that
    /// must not overwrite a malformed config has to ask whether the file exists;
    /// deriving that path independently would let the check drift away from the
    /// loader it guards (review of #813).
    public static func configURL(devRoot: String) -> URL {
        URL(fileURLWithPath: devRoot)
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    /// Whether a config file exists at all, independent of whether it decodes.
    public static func configExists(devRoot: String) -> Bool {
        FileManager.default.fileExists(atPath: configURL(devRoot: devRoot).path)
    }

    /// Load config from `{devRoot}/.claude/config.json`.
    ///
    /// Returns `nil` if the file doesn't exist or can't be decoded. Decode errors
    /// are logged so malformed configs are diagnosable.
    public static func loadConfig(devRoot: String) -> AppConfig? {
        loadConfig(from: configURL(devRoot: devRoot))
    }

    /// Load config from an explicit URL (internal, exposed for testing via @testable).
    static func loadConfig(from configURL: URL) -> AppConfig? {
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        do {
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            CrowLog.info("[ConfigStore] Failed to decode config at \(configURL.path): \(error.localizedDescription)")
            return nil
        }
    }

    /// Save config to `{devRoot}/.claude/config.json`.
    ///
    /// Creates the `.claude/` directory if needed. Both the directory (0o700) and the
    /// config file (0o600) are restricted to owner-only access.
    public static func saveConfig(_ config: AppConfig, devRoot: String) throws {
        let claudeDir = URL(fileURLWithPath: devRoot).appendingPathComponent(".claude", isDirectory: true)
        try saveConfig(config, to: claudeDir)
    }

    /// Save config to an explicit directory (internal, exposed for testing via @testable).
    static func saveConfig(_ config: AppConfig, to claudeDir: URL) throws {
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: claudeDir.path)

        let configURL = claudeDir.appendingPathComponent("config.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    /// Serializes `config.json` read-modify-write across concurrent writers
    /// (`set-config`, the `SecretRoutes` POSTs, `gateway-set` / `web-password-set`,
    /// `onJobRun`) so one save can't clobber another writer's just-loaded copy
    /// (review #10). Callers wrap their whole load → mutate → save in this.
    ///
    /// Process-local: this serializes writers *inside* one process, not against a
    /// separate one. That is why the CLI goes through the daemon over RPC rather
    /// than writing `config.json` itself.
    private static let configLock = NSLock()

    /// Run `body` while holding the shared config.json write lock.
    public static func withConfigLock<T>(_ body: () throws -> T) rethrows -> T {
        configLock.lock()
        defer { configLock.unlock() }
        return try body()
    }

    // MARK: - One-shot migrations

    /// Migrate a legacy global `logSync` opt-in to the per-workspace
    /// `uploadSessionLogs` checkbox (CROW-1070), once, at daemon boot.
    ///
    /// Runs under the config-write lock, before the collector poll and RPC serving
    /// start, so there is no writer to race. Reads the config file once; skips
    /// silently if it is absent or undecodable (never overwriting a malformed
    /// config with defaults, matching ``loadConfig``). Idempotent: once the removed
    /// keys are dropped by the re-encode, ``LogSyncMigration/migrate(config:rawJSON:)``
    /// returns `nil` and nothing is written.
    public static func migrateLogSyncAtBoot(devRoot: String) {
        withConfigLock {
            let url = configURL(devRoot: devRoot)
            guard let raw = try? Data(contentsOf: url),
                  let config = try? JSONDecoder().decode(AppConfig.self, from: raw),
                  let migrated = LogSyncMigration.migrate(config: config, rawJSON: raw)
            else { return }
            do {
                try saveConfig(migrated, devRoot: devRoot)
                CrowLog.info("[LogSyncMigration] carried a legacy logSync opt-in over to per-workspace uploadSessionLogs")
            } catch {
                CrowLog.info("[LogSyncMigration] failed to persist migrated config: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Import from CMUX workspace-repos.json

    /// Import config from `~/.claude/workspace-repos.json` (legacy CMUX format).
    ///
    /// CMUX was the predecessor tool. This imports workspace names, providers, CLI tools,
    /// hosts, and always-include repos. Fields that don't exist in Crow's config model
    /// (`worktreePattern`, `keywordSources`) are silently dropped.
    public static func importFromCMUX() -> (devRoot: String, config: AppConfig)? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cmuxPath = home.appendingPathComponent(".claude/workspace-repos.json")
        guard let data = try? Data(contentsOf: cmuxPath),
              let cmux = try? JSONDecoder().decode(WorkspaceConfig.self, from: data) else {
            return nil
        }

        let workspaces = cmux.workspaces.map { (name, entry) in
            WorkspaceInfo(
                name: name,
                provider: entry.provider,
                cli: entry.cli,
                host: entry.host,
                alwaysInclude: entry.alwaysInclude ?? [],
                taskProvider: entry.taskProvider,
                jiraProjectKey: entry.jiraProjectKey,
                jiraJQL: entry.jiraJQL,
                jiraSite: entry.jiraSite
            )
        }

        let config = AppConfig(
            workspaces: workspaces,
            defaults: ConfigDefaults(
                provider: cmux.defaults.provider,
                cli: cmux.defaults.cli,
                branchPrefix: cmux.defaults.branchPrefix,
                excludeDirs: cmux.defaults.excludeDirs
            )
        )

        return (devRoot: cmux.devRoot, config: config)
    }
}
