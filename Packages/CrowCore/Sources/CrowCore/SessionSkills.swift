import Foundation

/// The Crow skills a work, review or job session gets (crow#1989, ADR 0044).
///
/// Crow installs all its skills in `{devRoot}/.claude/skills/`, where only a
/// Manager finds them: Claude Code and Codex both look for project skills from
/// the working directory up to the root of its git repository, and a session's
/// worktree is a repository of its own. So the few skills those sessions can
/// use are written a second time, as one small plugin outside every
/// repository, and each launch names it:
///
/// - Claude Code, terminal: `--plugin-dir <plugin>`.
/// - Claude Code and Codex on the SDK runtime: the `skills_plugin` start option.
/// - Codex, terminal: a copy in Codex's plugin cache, which only a launch that
///   turns it on loads (`CodexSessionSkills`).
///
/// Both harnesses list a skill as `crow:<name>`. In Claude Code the bare
/// `/<name>` runs it too.
public enum SessionSkills {
    /// The skills in the plugin. Every other bundled skill sets up, triages or
    /// watches other sessions, so it stays a Manager's. A review gets
    /// `crow-review-pr` from its clone or in its first message, not from here.
    public static let names = ["crow-catch-up", "crow-cli", "crow-show-image"]

    /// The plugin's name, and so the prefix of each skill's: `crow:crow-cli`.
    public static let pluginName = "crow"

    /// The manifest, relative to the plugin's folder. Claude Code and Codex
    /// both read this one.
    public static let manifestPath = ".claude-plugin/plugin.json"

    public static let manifest = """
    {
      "name": "\(pluginName)",
      "description": "The Crow skills a work, review or job session can use. Written by Crow on every launch.",
      "version": "1.0.0"
    }

    """

    /// `{devRoot}/.claude/session-plugin`. Not under `.claude/skills/`, where a
    /// Manager would load these skills twice.
    public static func pluginDirectory(devRoot: String) -> String {
        (devRoot as NSString).appendingPathComponent(".claude/session-plugin")
    }

    /// The plugin's folder when it is installed, nil otherwise, so a launch
    /// never names a folder that isn't there.
    public static func installedPlugin(devRoot: String?) -> String? {
        guard let devRoot, !devRoot.isEmpty else { return nil }
        let directory = pluginDirectory(devRoot: devRoot)
        return isInstalled(at: directory) ? directory : nil
    }

    public static func isInstalled(at directory: String) -> Bool {
        FileManager.default.fileExists(atPath: (directory as NSString).appendingPathComponent(manifestPath))
    }

    /// Make `directory` hold exactly `files` (relative path → text) and the
    /// manifest. A file whose text is unchanged isn't touched, since running
    /// sessions read these. Anything else there is deleted: a plugin can carry
    /// hooks, and nothing but Crow's own files may ride into every session.
    public static func install(files: [String: String], at directory: String) throws {
        let fm = FileManager.default
        var wanted = files
        wanted[manifestPath] = manifest
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for path in try fm.subpathsOfDirectory(atPath: directory) {
            let isParent = wanted.keys.contains { $0.hasPrefix(path + "/") }
            guard wanted[path] == nil, !isParent else { continue }
            let full = (directory as NSString).appendingPathComponent(path)
            // Gone already when its folder was deleted first.
            if (try? fm.attributesOfItem(atPath: full)) != nil { try fm.removeItem(atPath: full) }
        }
        // The manifest last: it is what says the plugin is installed.
        for path in wanted.keys.sorted(by: { ($0 == manifestPath ? 1 : 0, $0) < ($1 == manifestPath ? 1 : 0, $1) }) {
            let full = (directory as NSString).appendingPathComponent(path)
            guard let text = wanted[path], (try? String(contentsOfFile: full, encoding: .utf8)) != text else { continue }
            try fm.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: full, atomically: true, encoding: .utf8)
        }
    }

    /// The installed plugin's files, relative path → text, without the
    /// manifest: what ``install(files:at:)`` takes to copy it somewhere else.
    public static func files(at directory: String) throws -> [String: String] {
        let fm = FileManager.default
        var files: [String: String] = [:]
        for path in try fm.subpathsOfDirectory(atPath: directory) where path != manifestPath {
            let full = (directory as NSString).appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            files[path] = try String(contentsOfFile: full, encoding: .utf8)
        }
        return files
    }
}
