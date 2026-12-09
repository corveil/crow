import CrowClaude
import CrowCore
import Foundation

// MARK: - Reviews on the SDK runtime (crow#1635)
//
// A review whose runtime is `sdk` runs its agent in an SDK runner, not a tmux
// pane. Its runner loads none of the clone's config (`ReviewSDKLaunch`), and
// its first message is the review skill, inlined. The clone, the prompt file,
// the skill copy and the bundled `settings.json` are prepared exactly as for
// a terminal review, so the session can move to a terminal later.
extension ReviewSessionController {
    /// The runtime a new review gets: `SDKRuntimeSettings.newSessionRuntime`
    /// for the review kind. An explicit `sdk` is refused while the flag is off
    /// or the review agent isn't Claude Code; with no choice, `byKind.review`
    /// applies, and only to Claude Code.
    nonisolated static func reviewRuntime(
        requested: AgentRuntime?, agent: AgentKind, settings: SDKRuntimeSettings
    ) throws -> AgentRuntime {
        try settings.newSessionRuntime(requested: requested, kind: .review, agent: agent)
    }

    /// How many times a review's first message is sent again. Only an
    /// `unavailable` send (no answer in time) is, under the same command id,
    /// which the runner applies once.
    static let firstMessageRetries = 1

    /// Start an SDK review's runner and send it the review prompt. The
    /// supervisor bounds each step (the runner coming up, then the message).
    ///
    /// When either fails, the review falls back to a terminal: the runner is
    /// stopped, the session moves to the terminal runtime, and a managed
    /// terminal launches the review from its prompt file, as any terminal
    /// review starts. The operator is told why.
    func launchSDKReview(sessionID: UUID, prompt: String) async {
        guard let runtime = owner.agentRuntime else {
            await fallBackToTerminalReview(sessionID, why: "this host has no SDK runtime")
            return
        }
        do {
            _ = try await runtime.start(session: sessionID)
            let messageID = UUID()
            var attempt = 0
            while true {
                do {
                    try await runtime.send(session: sessionID, content: [.text(prompt)], commandID: messageID, mode: .start)
                    break
                } catch AgentRuntimeError.unavailable(let why) where attempt < Self.firstMessageRetries {
                    attempt += 1
                    CrowLog.info("[ReviewSDK] session \(sessionID.uuidString): resending the first message (\(why))")
                }
            }
        } catch {
            await fallBackToTerminalReview(sessionID, why: error.localizedDescription)
            return
        }
        markPromptDispatched(sessionID)
        CrowLog.automation("[ReviewKickoff] sdk session \(sessionID) runner started with the review prompt")
    }

    /// The prompt went out: a later terminal launch resumes the conversation
    /// instead of sending the prompt again (`ClaudeCodeAgent.autoLaunchCommand`).
    private func markPromptDispatched(_ sessionID: UUID) {
        guard let idx = appState.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        appState.sessions[idx].reviewPromptDispatched = true
        store.mutate { data in
            if let i = data.sessions.firstIndex(where: { $0.id == sessionID }) {
                data.sessions[i].reviewPromptDispatched = true
            }
        }
    }

    private func fallBackToTerminalReview(_ sessionID: UUID, why: String) async {
        CrowLog.automation("[ReviewKickoff] sdk session \(sessionID) didn't start on the SDK runtime (\(why)); starting it in a terminal")
        if let runtime = owner.agentRuntime {
            // Nothing may still hold the conversation when the terminal starts.
            try? await runtime.stop(session: sessionID, reason: "stopped")
        }
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              session.agentRuntime == .sdk else { return }
        let body: String
        do {
            // `.restore(nil)`: the terminal review takes its mode from
            // `reviewAutoPermissionMode`, as any terminal review does.
            try owner.runtimeSwitch.finishOnTerminal(sessionID, openTerminal: true, permissionMode: .restore(nil))
            body = "The review couldn't start on the SDK runtime: \(why) Crow started it in a terminal instead."
        } catch {
            body = "The review couldn't start on the SDK runtime: \(why) Crow couldn't open a terminal for it either "
                + "(\(error.localizedDescription))."
        }
        if let current = appState.sessions.first(where: { $0.id == sessionID }) {
            owner.onRuntimeSwitchProblem?(current, body)
        }
    }
}

// MARK: - Moving an SDK review to a terminal (crow#1635, D6)

/// Why a review clone couldn't be made ready for a terminal agent.
public struct ReviewTerminalPrepError: Error, LocalizedError, Equatable {
    public let why: String
    public init(_ why: String) { self.why = why }
    public var errorDescription: String? { why }
}

extension ReviewSessionController {
    /// Make a review clone safe for a terminal Claude, before the TUI starts:
    /// what moving an SDK review to the terminal does first.
    ///
    /// While the review ran on the SDK, nothing in its clone was loaded, but
    /// the skill's `gh pr checkout` may have restored the PR author's config
    /// there, and a terminal Claude loads the clone's `.claude/`. So:
    /// 1. the daemon-side re-strip (`ReviewRestripRPC`, the same one
    ///    `crow review restrip` runs: ``ReviewCloneRestrip/paths``, never
    ///    through a symlinked parent);
    /// 2. Crow's bundled `.claude/settings.json`, written again (removed
    ///    first, so a failed write leaves none);
    /// 3. Crow's hooks for the session, written again into
    ///    `.claude/settings.local.json` (the re-strip removed it).
    ///
    /// Throws, having stopped at the first step that failed. The terminal
    /// launch adds the gateway's `env` block to `settings.local.json` itself.
    nonisolated static func prepareCloneForTerminal(
        session: Session, worktree: SessionWorktree?, devRoot: String?, crowPath: String?,
        bundledSettings: String = Scaffolder.bundledSettings()
    ) throws {
        guard let devRoot else { throw ReviewTerminalPrepError("Crow has no dev root to find the review clone in.") }
        let clone: String
        do {
            clone = try ReviewRestripRPC.clonePath(session: session, worktree: worktree, devRoot: devRoot)
        } catch {
            throw ReviewTerminalPrepError(error.localizedDescription)
        }
        let report = ReviewRestripRPC.restrip(clonePath: clone)
        guard report.isComplete else { throw ReviewTerminalPrepError(ReviewRestripRPC.incompleteMessage(report)) }
        guard writeBundledReviewSettings(clonePath: clone, content: bundledSettings) else {
            throw ReviewTerminalPrepError("Crow couldn't write its .claude/settings.json into \(clone).")
        }
        guard let crowPath else { return }
        do {
            try ClaudeHookConfigWriter().writeHookConfig(worktreePath: clone, sessionID: session.id, crowPath: crowPath)
        } catch {
            throw ReviewTerminalPrepError("Crow couldn't write its hooks into \(clone): \(error.localizedDescription)")
        }
    }
}

extension SessionService {
    /// The runtime a new review would get (crow#1635), or the reason an
    /// explicit `sdk` is refused. The `start-review` RPCs check it before
    /// anything is cloned.
    public func reviewRuntime(requested: AgentRuntime?, settings: SDKRuntimeSettings) throws -> AgentRuntime {
        try ReviewSessionController.reviewRuntime(
            requested: requested, agent: appState.agentKind(for: .review), settings: settings)
    }
}
