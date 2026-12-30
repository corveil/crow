import CrowCore
import CrowPersistence
import Foundation

/// The `Crow-Session: <id>` trailer on the commits a Manager makes (crow#2089).
///
/// Crow merges a Ship PR only when one of its commits names a session here
/// (`AutoMergeController.prHasCrowAuthoredCommit`). A work session gets the
/// trailer from its worktree: `setup.sh` and ``WorktreeSessionSettings`` write
/// a commit hook and Claude's `attribution.commit` there. A Manager has no
/// worktree of its own. It commits in any repo, also in one it added with plain
/// `git worktree add`, so the trailer goes where the Manager runs, twice:
///
/// - **In its environment**, for every agent: git's config-based hooks
///   (`hook.<name>.event` and `.command`, git 2.54 and later) run ``script`` as
///   a `prepare-commit-msg` hook beside whatever hooks the repo has. Nothing is
///   written into the repo, and an older git ignores the two keys. A commit
///   that a rebase or cherry-pick replays keeps its message: someone else may
///   have written it, and one of the Manager's own has its trailer already.
/// - **In a Claude Manager's own `.claude/settings.local.json`**:
///   `attribution.commit`, as a work session has it, which needs no hook.
///
/// Both only while `attributionTrailers` is on. A running Manager keeps the
/// environment it started with, so a change reaches it when it is relaunched.
public enum ManagerCommitTrailer {
    /// The script's file name, beside `store.json`, as
    /// ``SessionService/toolEnvScriptPath`` is: outside every repo.
    public static let fileName = "crow-manager-commit-msg.sh"

    /// What `git -c` passes to the git commands under it. One variable, so an
    /// agent that filters its commands' environment by name drops all of it or
    /// none: with `GIT_CONFIG_COUNT` it could drop only `GIT_CONFIG_KEY_0`
    /// (Codex can exclude `*KEY*`), and git refuses to run at all then.
    static let environmentKey = "GIT_CONFIG_PARAMETERS"

    /// The hook's friendly name in git's config.
    static let hookName = "crow-manager-session"

    // MARK: - The environment

    /// The variable that has git add the trailer, for a Manager's agent process.
    /// Empty for any other session, while `enabled` (`attributionTrailers`) is
    /// off, and when the script can't be written. What `base` already passes to
    /// git this way is kept.
    static func environment(
        for session: Session?, enabled: Bool, scriptPath: String,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        guard enabled, let session, session.isManager, ensureScript(at: scriptPath) else { return [:] }
        let ours = configParameters(scriptPath: scriptPath)
        let given = base[environmentKey] ?? ""
        guard !given.isEmpty else { return [environmentKey: ours] }
        return given.contains("hook.\(hookName).") ? [:] : [environmentKey: given + " " + ours]
    }

    /// `hook.<name>.event` and `.command`, quoted as `git -c` quotes them. The
    /// command always succeeds: a hook that fails, or a script that is gone,
    /// must not stop a commit.
    static func configParameters(scriptPath: String) -> String {
        let command = #"sh -c '[ ! -f "$0" ] || sh "$0" "$@"; exit 0' "# + quoted(scriptPath)
        return quoted("hook.\(hookName).event=prepare-commit-msg") + " "
            + quoted("hook.\(hookName).command=\(command)")
    }

    private static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    // MARK: - The script

    /// How the worktree hook (``WorktreeSessionSettings/commitHookBody``) finds
    /// its session: the file in the worktree's gitdir.
    static let worktreeSessionLookup = #"""
        [ -f "$SESSION_ID_FILE" ] || exit 0
        SESSION_ID="$(tr -d '[:space:]' < "$SESSION_ID_FILE" 2>/dev/null)"
        """#

    /// How the Manager's does: its own environment, and never in a worktree
    /// that belongs to a session, whose own hook names that session. Nor for a
    /// replayed commit, which this hook, unlike a worktree's, meets on branches
    /// other people wrote. git runs it for each one a rebase or a cherry-pick
    /// makes, also when either goes on after a conflict, and for `commit -C`.
    /// `CHERRY_PICK_HEAD` is asked for as a ref, since a reftable repo has no
    /// file for it.
    static let managerSessionLookup = #"""
        [ ! -f "$SESSION_ID_FILE" ] || exit 0
        for REPLAY in rebase-merge rebase-apply; do
          [ ! -e "$(git rev-parse --git-path "$REPLAY" 2>/dev/null)" ] || exit 0
        done
        ! git rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null 2>&1 || exit 0
        # `commit -C <other>` reuses a message; `--amend` gives HEAD.
        [ "$COMMIT_SOURCE" != commit ] || [ "${3:-}" = HEAD ] || exit 0
        SESSION_ID="$(printf '%s' "${CROW_SESSION_ID:-}" | tr -d '[:space:]')"
        """#

    /// The worktree hook with the Manager's lookup. Static, and one copy for
    /// every Manager: the id comes from the environment.
    static var script: String {
        WorktreeSessionSettings.commitHookBody
            .replacingOccurrences(of: worktreeSessionLookup, with: managerSessionLookup)
            .replacingOccurrences(
                of: """
                    # trailers to commit messages when missing. Resolves the session id from a
                    # CROW_SESSION_ID file in this worktree's gitdir, so sibling worktrees that
                    # don't carry one are no-ops. Never blocks a commit.
                    """,
                with: """
                    # trailers to commit messages when missing. For a Manager's commits (crow#2089):
                    # the session id is $CROW_SESSION_ID, and a worktree with a CROW_SESSION_ID file
                    # is left to its own session's hook. A commit replayed by a rebase or a
                    # cherry-pick keeps its message. Never blocks a commit.
                    # Written by Crow. Do not edit; Crow rewrites it.
                    """)
            + "\n"
    }

    /// Write ``script`` at `path` unless it is there already. Whether it is now.
    static func ensureScript(at path: String) -> Bool {
        let wanted = Data(script.utf8)
        if FileManager.default.contents(atPath: path) == wanted { return true }
        do {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try wanted.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            CrowLog.info("[ManagerCommitTrailer] Couldn't write \(path), so a Manager's commits may lack the "
                + "Crow-Session trailer: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Claude's settings

    /// Bring `attribution.commit` in `dirPath`'s `.claude/settings.local.json`
    /// into line for `session`: its trailer for a Claude Manager while `enabled`,
    /// and none that Crow wrote otherwise. One the operator wrote stays. A file
    /// that isn't a JSON object is left alone.
    static func writeSettings(for session: Session, dirPath: String, enabled: Bool) {
        let claudeDir = (dirPath as NSString).appendingPathComponent(".claude")
        let path = (claudeDir as NSString).appendingPathComponent("settings.local.json")
        var settings: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: path) {
            guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                CrowLog.info("[ManagerCommitTrailer] \(path) isn't a JSON object; its attribution stays as it is")
                return
            }
            settings = parsed
        }
        // Not the object Claude Code documents: someone else's, so not ours to change.
        if let given = settings["attribution"], !(given is [String: Any]) { return }
        var attribution = settings["attribution"] as? [String: Any] ?? [:]
        let current = attribution["commit"]
        let isCrows = (current as? String)?.contains("\nCrow-Session: ") == true
        guard current == nil || isCrows else { return }

        let wanted: String?
        if session.agentKind == .claudeCode {
            wanted = enabled
                ? WorktreeSessionSettings.commitTrailer(
                    agentDisplayName: CrowAttribution.agentDisplayName(for: session.agentKind), sessionID: session.id)
                : nil
        } else {
            // Another agent's Manager takes back only its own, from when it ran
            // Claude: a Claude Manager may share the folder.
            guard (current as? String)?.contains(session.id.uuidString) == true else { return }
            wanted = nil
        }
        guard current as? String != wanted else { return }
        attribution["commit"] = wanted
        settings["attribution"] = attribution.isEmpty ? nil : attribution
        do {
            try FileManager.default.createDirectory(atPath: claudeDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            // It can hold the gateway's key.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            CrowLog.info("[ManagerCommitTrailer] Couldn't write \(path): \(error.localizedDescription)")
        }
    }
}

extension SessionService {
    /// Where ``ManagerCommitTrailer/script`` lives.
    var managerCommitScriptPath: String {
        store.storeURL.deletingLastPathComponent().appendingPathComponent(ManagerCommitTrailer.fileName).path
    }

    /// `AppConfig.attributionTrailers`, read now. On, its default, when there is
    /// no config to read.
    var attributionTrailersOn: Bool {
        managerDevRoot().flatMap { ConfigStore.loadConfig(devRoot: $0) }?.attributionTrailers ?? true
    }

    /// ``ManagerCommitTrailer/environment(for:enabled:scriptPath:base:)`` for
    /// `session`'s agent. Reads the config only for a Manager.
    func managerCommitEnvironment(
        for session: Session?, base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        guard let session, session.isManager else { return [:] }
        return ManagerCommitTrailer.environment(
            for: session, enabled: attributionTrailersOn, scriptPath: managerCommitScriptPath, base: base)
    }

    /// What a new tmux window gets for `terminal`: ``artifactsEnv(sessionID:devRoot:)``,
    /// and for a Manager's agent pane the trailer. Not for its Shell tabs: what
    /// the operator commits there is theirs.
    func terminalEnv(_ terminal: SessionTerminal, session: Session?) -> [String: String] {
        let env = Self.artifactsEnv(sessionID: terminal.sessionID, devRoot: managerDevRoot())
        guard terminal.isAgentSurface(session: session) else { return env }
        return env.merging(managerCommitEnvironment(for: session)) { mine, _ in mine }
    }
}
