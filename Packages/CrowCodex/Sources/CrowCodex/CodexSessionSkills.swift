import CrowCore
import Foundation

/// How a terminal Codex session gets Crow's session skills (crow#1989).
///
/// Codex has no launch flag for a skills folder. It loads a plugin when two
/// things hold: a copy is in `$CODEX_HOME/plugins/cache/<marketplace>/<plugin>/<version>/`,
/// and the config enables `plugins.<plugin>@<marketplace>`. Crow writes the
/// copy and passes the second as a per-launch `-c`, never in `config.toml`. So
/// the Codex sessions Crow launches list the skills, and the ones the operator
/// starts outside Crow don't.
///
/// Checked on codex-cli 0.171.0 and 0.180.0 with `codex debug prompt-input`:
/// the skill is listed with the override and absent without it. The version
/// folder has to be a real one, since a symlink there isn't followed.
///
/// A Codex session on the SDK runtime doesn't use this: its runner names the
/// plugin with `skills/extraRoots/set`.
public enum CodexSessionSkills {
    static let marketplace = "crow-sessions"

    /// Goes after the `codex` binary, with a leading space like the other
    /// overrides. The key has no quotes: Codex splits it on dots as it is.
    public static let configOverride = " -c plugins.\(SessionSkills.pluginName)@\(marketplace).enabled=true"

    /// `local` is the version Codex itself gives a plugin from a local folder.
    public static func cacheDirectory(codexHome: String) -> String {
        (codexHome as NSString).appendingPathComponent(
            "plugins/cache/\(marketplace)/\(SessionSkills.pluginName)/local")
    }

    /// Copy the plugin the scaffold wrote under `devRoot`. Does nothing when
    /// there is none.
    public static func install(devRoot: String, codexHome: String) throws {
        guard let plugin = SessionSkills.installedPlugin(devRoot: devRoot) else { return }
        try SessionSkills.install(files: SessionSkills.files(at: plugin), at: cacheDirectory(codexHome: codexHome))
    }

    /// ``configOverride`` when the copy is there, else nothing.
    public static func launchOverride(codexHome: String) -> String {
        SessionSkills.isInstalled(at: cacheDirectory(codexHome: codexHome)) ? configOverride : ""
    }
}
