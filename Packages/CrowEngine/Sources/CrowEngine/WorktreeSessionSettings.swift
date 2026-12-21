import CrowCore
import Foundation

/// The per-worktree setup `/crow-workspace` gives a session, ported from
/// `skills/crow-workspace/setup.sh` for sessions crowd starts itself
/// (crow#1823, `spawn-child`).
///
/// - **`.claude/settings.local.json`** (`write_settings_local`): the
///   `attribution.commit` override with the `Crow-Session: <id>` trailer
///   (while `attributionTrailers` is on), the workspace's `sessionEnv` with
///   its `{{token}}`s filled in, and `CROW_SESSION_ID`, applied last so no
///   `sessionEnv` key can clobber it. Merged into what the file already
///   holds; written owner-only (it can hold a gateway key); kept out of git
///   through the worktree's `info/exclude`.
/// - **The `prepare-commit-msg` hook** (`install_commit_hook`): a
///   per-worktree `core.hooksPath` holding ``commitHookBody``, which adds
///   the trailers to hand-written commits, and the `CROW_SESSION_ID` file it
///   reads. Removed while `attributionTrailers` is off, as `setup.sh` does.
///
/// The gateway's `env` keys and the trust seed come from the SDK launch
/// itself (`SessionService.prepareAgentRuntimeLaunch`), which writes them
/// into the same file before the runner starts, exactly as it does for a
/// `/crow-workspace` session on the SDK runtime. `WorktreeSessionSettingsTests`
/// checks that the two together give the keys `setup.sh` writes for the same
/// workspace, and that ``commitHookBody`` is byte-identical to the script's.
public enum WorktreeSessionSettings {

    /// What the `{{token}}`s of a workspace's `sessionEnv` stand for
    /// (`substitute_session_env_tokens`). A ticketless session leaves the
    /// ticket tokens empty, as `setup.sh` does without `--ticket-*`.
    public struct Context: Sendable, Equatable {
        public var sessionID: UUID
        public var sessionName: String
        public var slug: String
        public var branch: String
        public var repo: String
        public var workspace: String
        public var worktreePath: String
        public var ticketNumber: String
        public var ticketURL: String

        public init(
            sessionID: UUID, sessionName: String, slug: String, branch: String, repo: String,
            workspace: String, worktreePath: String, ticketNumber: String = "", ticketURL: String = ""
        ) {
            self.sessionID = sessionID
            self.sessionName = sessionName
            self.slug = slug
            self.branch = branch
            self.repo = repo
            self.workspace = workspace
            self.worktreePath = worktreePath
            self.ticketNumber = ticketNumber
            self.ticketURL = ticketURL
        }
    }

    /// `git <args>` in `cwd`; stdout on success. Injected so tests can run a
    /// real repo in a temp folder and production uses the same runner as
    /// `start-work`.
    public typealias Git = @Sendable (_ args: [String], _ cwd: String) async -> Result<String, StartWorkIOError>

    /// The attribution trailer block (`setup.sh`'s `commit_trailer`).
    public static func commitTrailer(agentDisplayName: String, sessionID: UUID) -> String {
        "🐦‍⬛ Generated with \(agentDisplayName), orchestrated by Crow\n\n"
            + "Co-Authored-By: Claude <noreply@anthropic.com>\n"
            + "Crow-Session: \(sessionID.uuidString)"
    }

    /// A `sessionEnv` value with its `{{token}}`s filled in. Unknown tokens
    /// stay as written.
    public static func substitute(_ value: String, _ context: Context) -> String {
        var out = value
        for (token, replacement) in [
            ("session_name", context.sessionName), ("slug", context.slug), ("branch", context.branch),
            ("ticket_number", context.ticketNumber), ("repo", context.repo), ("workspace", context.workspace),
            ("worktree_path", context.worktreePath), ("ticket_url", context.ticketURL),
        ] {
            out = out.replacingOccurrences(of: "{{\(token)}}", with: replacement)
        }
        return out
    }

    /// `settings` with this session's keys merged in, as `write_settings_local`'s
    /// `jq` program merges them: `attribution.commit` when `attribution` is
    /// on, then the session env over any `env` already there, with
    /// `CROW_SESSION_ID` last. Keys it doesn't write are kept.
    public static func merged(
        _ settings: [String: Any], context: Context, sessionEnv: [String: String]?,
        attribution: Bool, agentDisplayName: String
    ) -> [String: Any] {
        var out = settings
        if attribution {
            var block = out["attribution"] as? [String: Any] ?? [:]
            block["commit"] = commitTrailer(agentDisplayName: agentDisplayName, sessionID: context.sessionID)
            out["attribution"] = block
        }
        var env = out["env"] as? [String: Any] ?? [:]
        for (key, value) in sessionEnv ?? [:] { env[key] = substitute(value, context) }
        env["CROW_SESSION_ID"] = context.sessionID.uuidString
        out["env"] = env
        return out
    }

    /// Write `.claude/settings.local.json` and install (or remove) the commit
    /// hook for `context`'s session, in `context.worktreePath`.
    ///
    /// - Parameters:
    ///   - workspace: the session's workspace, for its `sessionEnv`.
    ///   - attribution: `AppConfig.attributionTrailers`.
    ///   - agentKind: the session's agent, named in the trailer.
    public static func apply(
        _ context: Context, workspace: WorkspaceInfo?, attribution: Bool, agentKind: AgentKind, git: Git
    ) async throws {
        try writeSettings(
            context, sessionEnv: workspace?.sessionEnv, attribution: attribution,
            agentDisplayName: CrowAttribution.agentDisplayName(for: agentKind))
        await excludeSettings(worktreePath: context.worktreePath, git: git)
        if attribution {
            await installCommitHook(worktreePath: context.worktreePath, sessionID: context.sessionID, git: git)
        } else {
            await removeCommitHook(worktreePath: context.worktreePath, git: git)
        }
    }

    /// The settings file, merged and written owner-only.
    static func writeSettings(
        _ context: Context, sessionEnv: [String: String]?, attribution: Bool, agentDisplayName: String
    ) throws {
        let dir = (context.worktreePath as NSString).appendingPathComponent(".claude")
        let path = (dir as NSString).appendingPathComponent("settings.local.json")
        var existing: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: path) {
            // An unreadable file is a hand edit gone wrong; `jq` would fail on
            // it too. Refuse rather than drop what is in it.
            guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw StartWorkIOError("\(path) isn't a JSON object; fix or remove it")
            }
            existing = parsed
        }
        let merged = merged(
            existing, context: context, sessionEnv: sessionEnv, attribution: attribution,
            agentDisplayName: agentDisplayName)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
        try (data + Data("\n".utf8)).write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    /// Add `.claude/settings.local.json` to the worktree's `info/exclude`, once.
    static func excludeSettings(worktreePath: String, git: Git) async {
        guard case .success(let out) = await git(["rev-parse", "--git-path", "info/exclude"], worktreePath)
        else { return }
        let path = absolute(out.trimmingCharacters(in: .whitespacesAndNewlines), in: worktreePath)
        guard !path.isEmpty else { return }
        let existing = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let entry = ".claude/settings.local.json"
        guard !existing.split(whereSeparator: \.isNewline).contains(where: { $0 == entry }) else { return }
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let text = existing + "\n# Added by crow setup.sh\n\(entry)\n"
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// The per-worktree hook and its `CROW_SESSION_ID` file
    /// (`install_commit_hook`). Best effort, as in `setup.sh`: a failure
    /// leaves the trailer to `attribution.commit` and is logged.
    static func installCommitHook(worktreePath: String, sessionID: UUID, git: Git) async {
        guard case .success(let gitDirOut) = await git(["rev-parse", "--git-dir"], worktreePath),
              case .success(let idOut) = await git(["rev-parse", "--git-path", "CROW_SESSION_ID"], worktreePath)
        else {
            CrowLog.info("[WorktreeSessionSettings] Could not resolve the gitdir of \(worktreePath); no commit hook")
            return
        }
        let gitDir = absolute(gitDirOut.trimmingCharacters(in: .whitespacesAndNewlines), in: worktreePath)
        let idFile = absolute(idOut.trimmingCharacters(in: .whitespacesAndNewlines), in: worktreePath)
        let hooksDir = (gitDir as NSString).appendingPathComponent("hooks")
        _ = await git(["config", "--local", "extensions.worktreeConfig", "true"], worktreePath)
        _ = await git(["config", "--worktree", "core.hooksPath", hooksDir], worktreePath)
        do {
            try FileManager.default.createDirectory(atPath: hooksDir, withIntermediateDirectories: true)
            try (sessionID.uuidString + "\n").write(toFile: idFile, atomically: true, encoding: .utf8)
            let hook = (hooksDir as NSString).appendingPathComponent("prepare-commit-msg")
            try (commitHookBody + "\n").write(toFile: hook, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        } catch {
            CrowLog.info("[WorktreeSessionSettings] Could not install the commit hook in \(worktreePath): \(error.localizedDescription)")
        }
    }

    /// `remove_commit_hook`: the hook and its id file go; the config stays.
    static func removeCommitHook(worktreePath: String, git: Git) async {
        guard case .success(let gitDirOut) = await git(["rev-parse", "--git-dir"], worktreePath),
              case .success(let idOut) = await git(["rev-parse", "--git-path", "CROW_SESSION_ID"], worktreePath)
        else { return }
        let gitDir = absolute(gitDirOut.trimmingCharacters(in: .whitespacesAndNewlines), in: worktreePath)
        let hook = ((gitDir as NSString).appendingPathComponent("hooks") as NSString)
            .appendingPathComponent("prepare-commit-msg")
        try? FileManager.default.removeItem(atPath: hook)
        try? FileManager.default.removeItem(
            atPath: absolute(idOut.trimmingCharacters(in: .whitespacesAndNewlines), in: worktreePath))
    }

    /// git prints a path relative to the worktree for some `rev-parse`
    /// answers (`.git` in a main clone); anchor it.
    static func absolute(_ path: String, in cwd: String) -> String {
        guard !path.isEmpty, !path.hasPrefix("/") else { return path }
        return ((cwd as NSString).appendingPathComponent(path) as NSString).standardizingPath
    }

    /// The `prepare-commit-msg` hook. Byte-identical to the heredoc in
    /// `skills/crow-workspace/setup.sh`'s `install_commit_hook` (without its
    /// final newline, which the write adds); `WorktreeSessionSettingsTests`
    /// fails when they drift.
    public static let commitHookBody = #"""
#!/bin/sh
# Crow prepare-commit-msg hook (CROW-518).
# Idempotently appends `Crow-Session: <uuid>` and `Co-Authored-By: Claude`
# trailers to commit messages when missing. Resolves the session id from a
# CROW_SESSION_ID file in this worktree's gitdir, so sibling worktrees that
# don't carry one are no-ops. Never blocks a commit.
set -u

COMMIT_MSG_FILE="${1:-}"
COMMIT_SOURCE="${2:-}"

[ -n "$COMMIT_MSG_FILE" ] && [ -f "$COMMIT_MSG_FILE" ] || exit 0

# Merge / squash messages get crafted server-side later — leave them alone.
case "$COMMIT_SOURCE" in
  merge|squash) exit 0 ;;
esac

SESSION_ID_FILE="$(git rev-parse --git-path CROW_SESSION_ID 2>/dev/null)" || exit 0
[ -f "$SESSION_ID_FILE" ] || exit 0
SESSION_ID="$(tr -d '[:space:]' < "$SESSION_ID_FILE" 2>/dev/null)"
[ -n "$SESSION_ID" ] || exit 0

# Skip when the message body has no non-comment content (`git commit -m ""`
# or a `# …` template-only file). Without this, an empty commit attempt
# would grow a body and the resulting "git commit -m ''" no-op-fails path
# would surface a confusing-looking message.
if ! grep -vE '^[[:space:]]*#' "$COMMIT_MSG_FILE" 2>/dev/null \
   | grep -q '[^[:space:]]'; then
  exit 0
fi

ADD_CROW=1
# Skip the Crow-Session trailer when ANY Crow-Session line already exists —
# preserves a user-typed trailer even if its UUID differs from ours; the
# crow:merge gate only needs at least one matching known session UUID.
if grep -qE '^Crow-Session:[[:space:]]' "$COMMIT_MSG_FILE" 2>/dev/null; then
  ADD_CROW=0
fi

ADD_COAUTH=1
if grep -qE '^Co-Authored-By:[[:space:]]*Claude' "$COMMIT_MSG_FILE" 2>/dev/null; then
  ADD_COAUTH=0
fi

if [ "$ADD_CROW" -eq 0 ] && [ "$ADD_COAUTH" -eq 0 ]; then
  exit 0
fi

# Apply remaining additions in a single interpret-trailers call so the
# resulting block is blank-line-separated from the body and line-anchored
# (matches IssueTracker.crowSessionTrailerPattern with .anchorsMatchLines).
if [ "$ADD_CROW" -eq 1 ] && [ "$ADD_COAUTH" -eq 1 ]; then
  git interpret-trailers --in-place \
    --trailer "Crow-Session: $SESSION_ID" \
    --trailer "Co-Authored-By: Claude <noreply@anthropic.com>" \
    "$COMMIT_MSG_FILE" 2>/dev/null || true
elif [ "$ADD_CROW" -eq 1 ]; then
  git interpret-trailers --in-place \
    --trailer "Crow-Session: $SESSION_ID" \
    "$COMMIT_MSG_FILE" 2>/dev/null || true
elif [ "$ADD_COAUTH" -eq 1 ]; then
  git interpret-trailers --in-place \
    --trailer "Co-Authored-By: Claude <noreply@anthropic.com>" \
    "$COMMIT_MSG_FILE" 2>/dev/null || true
fi

exit 0
"""#
}
