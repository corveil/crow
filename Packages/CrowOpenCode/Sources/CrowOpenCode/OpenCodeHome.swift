import Foundation

/// The OpenCode data directory, resolved the way OpenCode itself resolves it:
/// `$XDG_DATA_HOME/opencode` when `XDG_DATA_HOME` is set and non-empty, otherwise
/// `~/.local/share/opencode`. An empty `XDG_DATA_HOME=` is treated as unset —
/// matching the XDG spec and the `XDG_CONFIG_HOME` handling in `LaunchScaffold` /
/// `OpenCodeHookConfigWriter` — so it never yields a CWD-relative path.
///
/// A single source of truth so the session-log collector and the historical
/// backfill both read the same store a user (or a launchd plist) that relocates
/// `XDG_DATA_HOME` has OpenCode write into (CROW-1096). This is the data-dir
/// analogue of `CodexHome`; it lives here (not `CodexHome`) because the
/// `sst/opencode` store is XDG-**data** rooted, whereas the hook/MCP config paths
/// are XDG-**config** rooted.
public enum OpenCodeHome {
    /// The resolved OpenCode data directory. `environment` is injectable for tests.
    public static func dataDir(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            return (xdg as NSString).appendingPathComponent("opencode")
        }
        return NSString(string: "~/.local/share/opencode").expandingTildeInPath
    }

    /// `<dataDir>/opencode.db` — the SQLite session store the user's own OpenCode
    /// (1.17.10+, Crow's documented window) writes, terminal sessions in Crow
    /// included. `OpenCodeStore` reads OpenCode 1's tables in it and OpenCode 2's;
    /// the pre-1.17 JSON object store under `<dataDir>/storage/` is legacy that
    /// upstream migrates into this database on upgrade, so it isn't read.
    public static func databasePath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        (dataDir(environment: environment) as NSString).appendingPathComponent("opencode.db")
    }

    /// The database Crow's own OpenCode sessions (on the SDK runtime) write:
    /// `~/.local/share/crow/opencode/crow.db`, or `crow.db` in `$CROW_OPENCODE_DATA`
    /// when that is an absolute path. The runner decides it (`opencodePaths` in
    /// `agent-runtime/opencode-server.mjs`), and this must name the same file
    /// (crow#2038). `$XDG_DATA_HOME` doesn't move it.
    public static func crowDatabasePath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let root: String
        if let named = environment["CROW_OPENCODE_DATA"], named.hasPrefix("/") {
            root = named
        } else {
            let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
            root = (home as NSString).appendingPathComponent(".local/share/crow/opencode")
        }
        return (root as NSString).appendingPathComponent("crow.db")
    }

    /// Every OpenCode database log sync and backfill read: the user's, then Crow's.
    public static func databasePaths(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        [databasePath(environment: environment), crowDatabasePath(environment: environment)]
    }
}
