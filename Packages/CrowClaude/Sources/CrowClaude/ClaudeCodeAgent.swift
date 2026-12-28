import Foundation
import CrowCore

/// `CodingAgent` conformer for Claude Code. Wraps the existing `ClaudeLauncher`
/// prompt/launch-command logic and bundles the Claude-specific hook writer
/// and state-machine signal source so the main app can treat everything
/// through the generic `CodingAgent` interface.
public struct ClaudeCodeAgent: CodingAgent {
    public let kind: AgentKind = .claudeCode
    public let displayName: String = "Claude Code"
    public let iconSystemName: String = "sparkles"
    public let supportsRemoteControl: Bool = true
    /// The common Claude Code build requests the alternate screen (`smcup`) —
    /// the ADR-0013 alt-buffer sediment kill, for which the client caps xterm
    /// scrollback to 0. But some builds render INLINE and never enter the alt
    /// buffer; those must scroll like a shell. So this is only the pre-window
    /// prior — `list-terminals` reports `uses_alternate_screen` from a per-window
    /// runtime `#{alternate_on}` read (CROW-1023), which routes each build
    /// correctly. Do not clamp `history-limit` either way.
    public let usesAlternateScreen: Bool = true
    public let launchCommandToken: String = "claude"
    public let hookConfigWriter: any HookConfigWriter
    public let stateSignalSource: any StateSignalSource

    /// The folder of the skills a work, review or job session gets
    /// (``SessionSkills``, crow#1989), read at each launch. The daemon passes
    /// its dev root's; the default is none, so a test never reads the live one.
    public let skillsPlugin: @Sendable () -> String?

    private let launcher: ClaudeLauncher

    /// Last-resort search paths for the `claude` binary, used only when the
    /// configured `BinaryOverrides` and a PATH walk both miss. Claude Code
    /// installs via its installer to `~/.local/bin/claude` by default, which
    /// is the first hit on most setups; the homebrew paths cover users who
    /// symlinked the CLI into a system location (CROW-484).
    public let fallbackCandidates: [String] = [
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/claude").path,
        "/usr/local/bin/claude",
        "/opt/homebrew/bin/claude",
    ]

    public init(
        hookConfigWriter: any HookConfigWriter = ClaudeHookConfigWriter(),
        stateSignalSource: any StateSignalSource = ClaudeHookSignalSource(),
        skillsPlugin: @escaping @Sendable () -> String? = { nil }
    ) {
        self.hookConfigWriter = hookConfigWriter
        self.stateSignalSource = stateSignalSource
        self.skillsPlugin = skillsPlugin
        self.launcher = ClaudeLauncher()
    }

    /// Claude Code writes one NDJSON transcript per session under a per-project
    /// directory named by slugifying the working directory:
    /// `~/.claude/projects/<slug>/<claude-session-uuid>.jsonl`, where the slug
    /// replaces every non-alphanumeric character of the absolute worktree path
    /// with `-` (CROW-1056; verified against a live `~/.claude/projects`).
    ///
    /// That slug makes Claude the one harness whose durable logs are partitioned
    /// by working directory, so a Crow worktree path maps directly to its
    /// transcripts. When the Claude session id is known (`harnessSessionID`,
    /// resolved from telemetry) the exact file is returned; otherwise the whole
    /// project-slug directory — every Claude session that ran in this worktree —
    /// is returned and the collector concatenates it into one transcript.
    public func logSources(worktreePath: String, harnessSessionID: String?) -> [AgentLogSource] {
        let projectDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects", isDirectory: true)
            .appendingPathComponent(AgentLogSource.posixPathSlug(worktreePath), isDirectory: true)
        if let sid = harnessSessionID?.trimmingCharacters(in: .whitespaces), !sid.isEmpty {
            return [.file(projectDir.appendingPathComponent("\(sid).jsonl").path, format: .jsonl)]
        }
        return [.directory(projectDir.path, format: .jsonl, fileExtension: "jsonl")]
    }

    public func autoLaunchCommand(
        session: Session,
        worktreePath: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?
    ) -> String? {
        // A Manager reads the dev root's own skills, so it gets no plugin.
        let claudePath = (launchBinary() ?? "claude")
            + (session.kind == .manager ? "" : ClaudeLaunchArgs.skillsPluginSuffix(skillsPlugin()))
        // CROW-1215: `argsSuffix` must not grow `--permission-prompts none`.
        // That flag is print-mode only (`claude -p`); this path is the
        // interactive TUI. Launch tests pin the omission.
        let rcArgs = ClaudeLaunchArgs.argsSuffix(
            remoteControl: remoteControlEnabled,
            sessionName: session.name,
            autoPermissionMode: autoPermissionMode
        )

        // OTEL telemetry env-var prefix when Crow's OTLP receiver is up.
        let envPrefix: String
        if let port = telemetryPort {
            let vars = ClaudeLaunchArgs.telemetryEnv(port: port, sessionID: session.id)
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            envPrefix = "export \(vars) && "
        } else {
            envPrefix = ""
        }

        // Review/job sessions read their pre-written prompt file on first
        // launch only — on subsequent app restarts, fall through to
        // `--continue` so the existing conversation resumes instead of
        // re-running the entire prompt (CROW-224, CROW-317). Work sessions
        // always resume. `reviewPromptDispatched` is reused as the generic
        // "initial prompt dispatched" gate.
        let initialPromptFile: String?
        switch session.kind {
        case .review:         initialPromptFile = ".crow-review-prompt.md"
        case .job:            initialPromptFile = ".crow-job-prompt.md"
        case .work, .manager: initialPromptFile = nil
        }
        if let initialPromptFile, !session.reviewPromptDispatched {
            let promptPath = (worktreePath as NSString)
                .appendingPathComponent(initialPromptFile)
            return envPrefix + ShellLaunchArgs.evalPromptLaunch(
                prefix: claudePath + rcArgs,
                promptPath: promptPath)
        }
        // A session whose conversation moved between the terminal and the SDK
        // runtime (crow#1624) resumes it by id, in the permission mode it ran
        // in. `--continue` would skip a conversation the SDK wrote and could
        // open a different one. With no id yet there is nothing to resume by,
        // so it falls through to `--continue` like any work session.
        if session.resumeByID, HarnessConversationID.sanitize(session.harnessConversationID) != nil {
            let args = ClaudeLaunchArgs.argsSuffix(
                remoteControl: remoteControlEnabled,
                sessionName: session.name,
                autoPermissionMode: autoPermissionMode,
                permissionMode: session.agentPermissionMode)
            return "\(envPrefix)\(claudePath)\(ClaudeLaunchArgs.resumeSuffix(session.harnessConversationID))\(args)\n"
        }
        // Production Managers launch via `managerLaunchCommand`, not this path
        // (`isManaged: false`). Keep the branch honest anyway: resume-by-id,
        // never cwd-scoped `--continue` (CROW-1281).
        if session.kind == .manager {
            return "\(envPrefix)\(claudePath)\(ClaudeLaunchArgs.resumeSuffix(session.harnessConversationID))\(rcArgs)\n"
        }
        return "\(envPrefix)\(claudePath)\(rcArgs) --continue\n"
    }

    public func generatePrompt(
        session: Session,
        worktrees: [SessionWorktree],
        ticketURL: String?,
        provider: Provider?,
        codeProvider: Provider?
    ) async -> String {
        await launcher.generatePrompt(
            session: session,
            worktrees: worktrees,
            ticketURL: ticketURL,
            provider: provider,
            codeProvider: codeProvider
        )
    }

    public func launchCommand(
        sessionID: UUID,
        worktreePath: String,
        prompt: String
    ) async throws -> String {
        try await launcher.launchCommand(
            sessionID: sessionID,
            worktreePath: worktreePath,
            prompt: prompt,
            skillsPlugin: skillsPlugin()
        )
    }

    /// `claude --resume <id>` searches every project under `~/.claude/projects`,
    /// not only the current folder's, since Claude Code 2.1.223 (CLI reference:
    /// "Before v2.1.223, the ID search covered only the current project
    /// directory and its git worktrees"). The resumed conversation keeps
    /// writing its original transcript, which `HarnessTranscriptLocator` finds
    /// by id (crow#1348).
    public var resumesConversationFromAnyFolder: Bool { true }

    public func managerLaunchCommand(
        sessionName: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?,
        conversationID: String? = nil
    ) -> String {
        managerLaunchCommand(
            sessionName: sessionName, remoteControlEnabled: remoteControlEnabled,
            autoPermissionMode: autoPermissionMode, telemetryPort: telemetryPort,
            conversationID: conversationID, permissionMode: nil)
    }

    /// The same, with a stored permission mode (crow#1634): a Manager whose
    /// conversation moved off the SDK runtime comes back in the mode it ran in
    /// there, as a work session does (crow#1624). Only
    /// ``ClaudeLaunchArgs/resumablePermissionModes`` count, so never
    /// bypassed permissions; anything else falls back to `autoPermissionMode`.
    public func managerLaunchCommand(
        sessionName: String,
        remoteControlEnabled: Bool,
        autoPermissionMode: Bool,
        telemetryPort: UInt16?,
        conversationID: String?,
        permissionMode: String?
    ) -> String {
        let claudePath = launchBinary() ?? "claude"
        // Resume-by-id when Crow has captured this Manager's Claude session
        // UUID (CROW-1281). Never `--continue`: extra Managers sharing a cwd
        // would all grab the same "last in this folder." A missing id is a
        // first launch (or a session that hasn't hooked yet) — fresh TUI.
        return claudePath
            + ClaudeLaunchArgs.resumeSuffix(conversationID)
            + ClaudeLaunchArgs.argsSuffix(
                remoteControl: remoteControlEnabled,
                sessionName: sessionName,
                autoPermissionMode: autoPermissionMode,
                permissionMode: permissionMode
            )
    }

    /// Claude Code's `/rename` keeps the claude.ai Remote Control panel label
    /// (and local session title) in sync with Crow (CROW-354 / CROW-629).
    public func sessionRenameSlashCommand(newName: String) -> String? {
        "/rename \(newName)\n"
    }
}
