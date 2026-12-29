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
    /// or the review agent isn't one the SDK runs; with no choice,
    /// `byKind.review` applies, only to those. A Codex (crow#1875) or OpenCode
    /// (crow#2039) review also needs `host`, this host's runtime check, to say
    /// its agent starts here; its runner loads none of the clone's config.
    nonisolated static func reviewRuntime(
        requested: AgentRuntime?, agent: AgentKind, settings: SDKRuntimeSettings, host: AgentRuntimeStatus? = nil
    ) throws -> AgentRuntime {
        try settings.newSessionRuntime(requested: requested, kind: .review, agent: agent, host: host)
    }

    /// How many times a review's first message is sent again. Only an
    /// `unavailable` send (no answer in time) is, under the same command id,
    /// which the runner applies once.
    static let firstMessageRetries = 1

    /// The first message's command id, derived from the session the way
    /// recovery derives its own (#1625): every send of it, a retry or a
    /// re-drive after a `crowd` restart, is the same message, which a runner
    /// applies once.
    nonisolated static func firstMessageID(sessionID: UUID) -> UUID {
        AgentRuntimeRecoveryPolicy.messageUUID(for: "review:\(sessionID.uuidString.lowercased()):kickoff")
    }

    /// An SDK review whose kickoff a `crowd` exit cut short, or an OpenCode
    /// one that failed: still open, on the SDK runtime, its prompt not marked
    /// sent. Nothing else re-drives one: recovery acts on a cut turn, and
    /// there is no terminal to launch the prompt file. Not one the crash limit
    /// stopped, which waits for a message (crow#2037).
    ///
    /// A Claude Code or Codex review with a conversation isn't one: their
    /// runners report its id only once a turn runs, so the prompt got there.
    /// OpenCode's reports it as soon as the session loads, before any message
    /// (crow#2039), so its id says nothing: ``briefReachedAgent(_:)`` does.
    nonisolated static func kickoffWasCut(_ session: Session) -> Bool {
        session.kind == .review && session.agentRuntime == .sdk && !session.reviewPromptDispatched
            && (session.agentKind == .openCode || (session.harnessConversationID ?? "").isEmpty)
            && session.status != .completed && session.status != .archived && !session.isAgentCrashStopped
    }

    /// Whether an OpenCode review's first message opened its turn, by crowd's
    /// event store, though it was never marked sent: crowd stopped before it
    /// could, or the runner's answer never came. No conversation, or no store,
    /// is no turn.
    private func briefReachedAgent(_ sessionID: UUID) async throws -> Bool {
        guard let session = appState.sessions.first(where: { $0.id == sessionID }), session.agentKind == .openCode,
              !(session.harnessConversationID ?? "").isEmpty, let records = owner.agentRecords else { return false }
        return try await records.hasTurn(session: sessionID, messageID: Self.firstMessageID(sessionID: sessionID))
    }

    /// Re-drive every SDK review whose kickoff a `crowd` exit cut short
    /// (crow#1635), and wait for them. crowd calls it once at startup, after
    /// the runners are reattached and recovery has run, and before the
    /// flag-off reconciler. Each review gets its brief under its first
    /// message's id, rendered again from Crow's own inputs
    /// (``sdkReviewBrief(prURL:agentKind:reviewBlocking:reviewInstructions:bundledSkill:)``),
    /// never read from the clone. If it can't be sent, the review falls back
    /// to a terminal review, as at kickoff, or stays where it is for OpenCode.
    /// Returns the reviews it re-drove.
    @discardableResult
    func resumeCutSDKKickoffs() async -> [UUID] {
        var cut: [UUID] = []
        for id in appState.sessions.filter(Self.kickoffWasCut).map(\.id) where !sdkKickoffsInFlight.contains(id) {
            do {
                if try await briefReachedAgent(id) { markPromptDispatched(id) } else { cut.append(id) }
            } catch {
                // Sent again it could run twice: the next start looks again.
                CrowLog.automation("[ReviewKickoff] sdk session \(id): can't tell whether its first message went out (\(error.localizedDescription)); not sending it")
            }
        }
        // Side by side, each bounded by the supervisor's start and send.
        let kickoffs = cut.map { id in Task { @MainActor in await self.resumeCutKickoff(id) } }
        for kickoff in kickoffs { await kickoff.value }
        return cut
    }

    private func resumeCutKickoff(_ sessionID: UUID) async {
        CrowLog.automation("[ReviewKickoff] resume sdk session \(sessionID): crowd stopped before its first message went out")
        // The PR the review was created for, from Crow's own record of it.
        // The clone's prompt file isn't read: the clone holds the PR head.
        guard let session = appState.sessions.first(where: { $0.id == sessionID }),
              let prURL = appState.links(for: sessionID).first(where: { $0.linkType == .pr })?.url
                ?? session.ticketURL,
              let parsed = Session.parseReviewPR(url: prURL) else {
            await fallBackToTerminalReview(
                sessionID,
                why: "Crow restarted before the review's first message went out, and the review has no pull request link to rebuild it from.")
            return
        }
        let policy = reviewPolicy("\(parsed.owner)/\(parsed.repo)")
        let prompt = Self.sdkReviewBrief(
            prURL: prURL, agentKind: session.agentKind, reviewBlocking: policy.blocking,
            reviewInstructions: policy.instructions)
        await launchSDKReview(sessionID: sessionID, prompt: prompt)
    }

    /// Start an SDK review's runner and send it the review prompt. The
    /// supervisor bounds each step (the runner coming up, then the message).
    ///
    /// When either fails, the review falls back to a terminal: the runner is
    /// stopped, the session moves to the terminal runtime, and a managed
    /// terminal launches the review from its prompt file, as any terminal
    /// review starts. The operator is told why. An OpenCode review doesn't
    /// fall back (``fallBackToTerminalReview(_:why:)``).
    func launchSDKReview(sessionID: UUID, prompt: String) async {
        guard sdkKickoffsInFlight.insert(sessionID).inserted else { return }
        defer { sdkKickoffsInFlight.remove(sessionID) }
        guard let runtime = owner.agentRuntime else {
            await fallBackToTerminalReview(sessionID, why: "this host has no SDK runtime")
            return
        }
        do {
            _ = try await runtime.start(session: sessionID)
            let messageID = Self.firstMessageID(sessionID: sessionID)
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

    /// Start a review that couldn't start on the SDK runtime in a terminal, and
    /// tell the operator why. Not an OpenCode one (crow#2039): its start is also
    /// refused when something of the pull request's own config loaded, and a
    /// terminal OpenCode loads all of it. It stays on the SDK runtime, stopped;
    /// a restart of crowd tries it again while its first message hasn't gone
    /// out (``kickoffWasCut(_:)``). One whose message got there after all, its
    /// answer lost, has its brief: a message goes on from it.
    private func fallBackToTerminalReview(_ sessionID: UUID, why: String) async {
        if let session = appState.sessions.first(where: { $0.id == sessionID }), session.agentKind == .openCode {
            CrowLog.automation("[ReviewKickoff] sdk session \(sessionID) didn't start on the SDK runtime (\(why)); not starting OpenCode in a terminal")
            if let runtime = owner.agentRuntime { try? await runtime.stop(session: sessionID, reason: "stopped") }
            let briefed = (try? await briefReachedAgent(sessionID)) ?? false
            if briefed { markPromptDispatched(sessionID) }
            guard let current = appState.sessions.first(where: { $0.id == sessionID }), current.agentRuntime == .sdk else { return }
            if briefed {
                owner.onRuntimeSwitchProblem?(
                    current, "The review started on the SDK runtime, but Crow lost touch with it and stopped it: \(why) "
                        + "It has its instructions. Send it a message to go on.")
                return
            }
            owner.onRuntimeSwitchProblem?(
                current, "The review couldn't start on the SDK runtime: \(why) Crow doesn't start it in a terminal, "
                    + "where OpenCode loads the pull request's own config, so it is stopped. Once that is fixed, "
                    + "restart Crow, or delete this review and start it again.")
            return
        }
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
            body = "The review couldn't start on the SDK runtime: \(why) Crow couldn't open a terminal for it either: "
                + error.localizedDescription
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
    /// 3. for a Claude Code review, Crow's hooks for the session, written
    ///    again into `.claude/settings.local.json` (the re-strip removed it).
    ///
    /// A review on another agent (a Codex SDK review whose runner didn't
    /// start, crow#1875) gets no Claude hooks: its terminal launch writes its
    /// own agent's (Codex: `.codex/hooks.json`), as any terminal review of
    /// that agent gets. Codex also reads `.claude/settings.local.json`
    /// (``AgentLaunchController/readsClaudeCompatSettings(_:)``), so both
    /// sets there could report every event twice.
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
        guard let crowPath, session.agentKind == .claudeCode else { return }
        do {
            try ClaudeHookConfigWriter().writeHookConfig(worktreePath: clone, sessionID: session.id, crowPath: crowPath)
        } catch {
            throw ReviewTerminalPrepError("Crow couldn't write its hooks into \(clone): \(error.localizedDescription)")
        }
    }
}

extension SessionService {
    /// Re-drive SDK reviews whose kickoff a `crowd` exit cut short
    /// (crow#1635). crowd's startup awaits it before the flag-off reconciler.
    @discardableResult
    public func resumeCutSDKReviewKickoffs() async -> [UUID] {
        await review.resumeCutSDKKickoffs()
    }

    /// The runtime a new review would get (crow#1635), or the reason an
    /// explicit `sdk` is refused. The `start-review` RPCs check it before
    /// anything is cloned.
    public func reviewRuntime(
        requested: AgentRuntime?, settings: SDKRuntimeSettings, host: AgentRuntimeStatus? = nil
    ) throws -> AgentRuntime {
        try ReviewSessionController.reviewRuntime(
            requested: requested, agent: appState.agentKind(for: .review), settings: settings,
            host: host ?? sdkHostStatus())
    }
}
