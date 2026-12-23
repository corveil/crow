import Foundation
import Testing
@testable import CrowCodex
@testable import CrowCore

/// CROW-1542: a Codex `.work` / `.job` / `.review` restart resumes the
/// session's own thread by id, never `resume --last`, which reopened Codex's
/// Guardian auto-review subagent thread or another worktree's thread. All
/// rollouts here are synthetic, in a scratch sessions dir.
@Suite("CodexSessionThread")
struct CodexSessionThreadTests {
    private let cwd = "/Users/test/dev/acme/acme-api-42-fix-thing"
    private let otherCwd = "/Users/test/dev/acme/acme-api-43-other-thing"
    /// The Crow session was created an hour ago; its threads came after.
    private let sessionCreated = Date().addingTimeInterval(-3600)
    private func at(_ minutesAfterSession: Double) -> Date {
        sessionCreated.addingTimeInterval(minutesAfterSession * 60)
    }

    private func resume(_ fx: CodexRolloutFixture, recorded: String? = nil, provider: String = "openai") -> String? {
        CodexSessionThread.resumeID(
            recorded: recorded, cwd: cwd, notBefore: sessionCreated,
            provider: provider, sessionsDir: fx.sessionsDir)
    }

    // MARK: Picking the thread

    @Test func recordedIDWinsOverANewerEligibleThread() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd, created: at(1), modified: at(5))
        fx.write(cwd: cwd, created: at(10), modified: at(20))   // e.g. a /new
        #expect(resume(fx, recorded: own) == own)
    }

    /// The ticket's acceptance test.
    @Test func newerSubagentRolloutInTheSameCwdIsNotPickedOverTheSessionsThread() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd, created: at(1), modified: at(5))
        fx.write(cwd: cwd, source: .subagentReview, threadSource: "subagent",
                 sessionID: own, created: at(6), modified: at(30))
        fx.write(cwd: cwd, source: .internalGuardian, threadSource: "guardian_review",
                 created: at(7), modified: at(31))
        fx.write(cwd: cwd, source: .subagentThreadSpawn(parent: own), threadSource: nil,
                 parentThreadID: own, created: at(8), modified: at(32))
        // No recorded id: the scan must still skip all three.
        #expect(resume(fx) == own)
        // A recorded id that is itself a subagent's is not trusted either.
        let guardian = fx.write(cwd: cwd, source: .internalGuardian, threadSource: "guardian_review",
                                created: at(9), modified: at(33))
        #expect(resume(fx, recorded: guardian) == own)
    }

    @Test func newerRolloutFromAnotherCwdIsSkipped() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd, created: at(1), modified: at(5))
        let other = fx.write(cwd: otherCwd, created: at(2), modified: at(40))
        #expect(resume(fx) == own)
        // Even when a hook somehow recorded the other worktree's thread.
        #expect(resume(fx, recorded: other) == own)
    }

    @Test func noEligibleThreadMeansAFreshLaunch() {
        let fx = CodexRolloutFixture()
        #expect(resume(fx) == nil)
        fx.write(cwd: otherCwd, created: at(1))
        fx.write(cwd: cwd, source: .subagentReview, threadSource: "subagent", created: at(2))
        fx.write(cwd: nil, created: at(3))
        #expect(resume(fx) == nil)
        // A recorded id whose rollout is gone, with nothing else eligible.
        #expect(resume(fx, recorded: UUID().uuidString.lowercased()) == nil)
    }

    /// A reverted thread's rollout is `rollout-<ts>-<threadId>_<rolloutId>.jsonl`.
    /// The recorded id must still find it, so it keeps winning over a newer
    /// eligible thread (review of #1583).
    @Test func recordedIDFindsARevertedThreadsRollout() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd, created: at(1), modified: at(5),
                           revertedRolloutID: "019a0000-0000-7000-8000-0000000000aa")
        fx.write(cwd: cwd, created: at(10), modified: at(20))
        #expect(CodexRollout.path(conversationID: own, sessionsDir: fx.sessionsDir)?
            .hasSuffix("-\(own)_019a0000-0000-7000-8000-0000000000aa.jsonl") == true)
        #expect(resume(fx, recorded: own) == own)
        // The Manager's provider read uses the same locator.
        #expect(CodexThreadProvider.recordedProvider(conversationID: own, sessionsDir: fx.sessionsDir) == "openai")
    }

    /// An archived thread (crow#1874): Codex moves its rollout to one flat
    /// `archived_sessions` folder. A terminal restart doesn't resume it, and
    /// the runtime switch reads it from there with `archivedMeta`.
    @Test func anArchivedThreadIsReadOnlyFromArchivedSessions() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd, created: at(1), modified: at(5))
        fx.archive(own)
        #expect(CodexRollout.path(conversationID: own, sessionsDir: fx.sessionsDir) == nil)
        #expect(CodexSessionThread.meta(conversationID: own, sessionsDir: fx.sessionsDir) == nil)
        #expect(resume(fx, recorded: own) == nil, "a terminal restart starts fresh rather than resume it")
        let meta = CodexSessionThread.archivedMeta(conversationID: own, archivedDir: fx.archivedDir)
        #expect(meta?.id == own)
        #expect(meta?.cwd == cwd)
        #expect(meta?.modelProvider == "openai")
        #expect(meta?.isSubagent == false)
        #expect(CodexSessionThread.archivedMeta(conversationID: "019a0000-0000-7000-8000-000000000000", archivedDir: fx.archivedDir) == nil)
        #expect(CodexRollout.archivedPath(conversationID: "../\(own)", archivedDir: fx.archivedDir) == nil)
        #expect(CodexSessionThread.archivedMeta(conversationID: own, archivedDir: fx.root.appendingPathComponent("none").path) == nil)
    }

    @Test func recordedIDWithNoRolloutFallsBackToTheScan() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd, created: at(1))
        #expect(resume(fx, recorded: "019a0000-0000-7000-8000-000000000000") == own)
    }

    /// The Manager's provider gate (CROW-1409) applies: Codex ≥ 0.168 exits
    /// to the shell on a cross-provider resume (CROW-1521).
    @Test func threadsUnderAnotherProviderAreSkipped() {
        let fx = CodexRolloutFixture()
        let older = fx.write(cwd: cwd, provider: "openai", created: at(1), modified: at(2))
        let routed = fx.write(cwd: cwd, provider: "crow-corveil", created: at(3), modified: at(10))
        fx.write(cwd: cwd, provider: nil, created: at(4), modified: at(11))   // unknown = mismatch
        #expect(resume(fx, recorded: routed, provider: "openai") == older)
        #expect(resume(fx, recorded: routed, provider: "crow-corveil") == routed)
        #expect(resume(fx, provider: "corveil") == nil)
    }

    @Test func aRolloutFromBeforeTheSessionIsNotItsConversation() {
        let fx = CodexRolloutFixture()
        // Same worktree path, an earlier life (deleted and recreated).
        fx.write(cwd: cwd, created: sessionCreated.addingTimeInterval(-7200),
                 modified: sessionCreated.addingTimeInterval(-7000))
        #expect(resume(fx) == nil)
        let own = fx.write(cwd: cwd, created: at(1))
        #expect(resume(fx) == own)
    }

    @Test func newestByLastWriteNotByCreation() {
        let fx = CodexRolloutFixture()
        fx.write(cwd: cwd, created: at(10), modified: at(11))
        let resumedLater = fx.write(cwd: cwd, created: at(1), modified: at(50))
        #expect(resume(fx) == resumedLater)
    }

    @Test func cwdMatchIsPathStandardized() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd + "/", created: at(1))
        #expect(resume(fx) == own)
    }

    // MARK: session_meta parsing

    @Test func metaMarksEverySubagentShape() throws {
        func meta(_ payload: [String: Any]) throws -> CodexRolloutMeta? {
            var p: [String: Any] = ["id": "t1", "cwd": cwd, "model_provider": "openai"]
            p.merge(payload) { $1 }
            let data = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": p])
            return CodexRolloutMeta(sessionMetaLine: data)
        }
        #expect(try meta(["source": "cli", "thread_source": "user", "session_id": "t1"])?.isSubagent == false)
        #expect(try meta([:])?.isSubagent == false)   // pre-`source` rollouts
        #expect(try meta(["source": "exec"])?.isSubagent == false)
        #expect(try meta(["source": ["subagent": "review"]])?.isSubagent == true)
        #expect(try meta(["source": ["subagent": ["thread_spawn": ["depth": 1]]]])?.isSubagent == true)
        #expect(try meta(["source": ["internal": "guardian"]])?.isSubagent == true)
        #expect(try meta(["source": "subagent"])?.isSubagent == true)
        #expect(try meta(["thread_source": "subagent"])?.isSubagent == true)
        #expect(try meta(["thread_source": "guardian_review"])?.isSubagent == true)
        #expect(try meta(["thread_source": "memory_consolidation"])?.isSubagent == true)
        #expect(try meta(["parent_thread_id": "t0"])?.isSubagent == true)
        #expect(try meta(["session_id": "t0"])?.isSubagent == true)
        // Not a session_meta line, or no id.
        let event = try JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["id": "t1"]])
        #expect(CodexRolloutMeta(sessionMetaLine: event) == nil)
        #expect(try meta(["id": ""]) == nil)
    }

    // MARK: Launch commands

    private func agent(_ fx: CodexRolloutFixture?, autoReview: Bool = false) -> OpenAICodexAgent {
        let dir = fx?.sessionsDir
        return OpenAICodexAgent(
            threadProviders: .init(
                recorded: { _ in "openai" }, configured: { "openai" }, sessionsDir: { dir }),
            autoReviewSupported: autoReview)
    }

    private func session(_ kind: SessionKind, recorded: String? = nil) -> Session {
        var s = Session(name: "s", kind: kind, agentKind: .codex, createdAt: sessionCreated,
                        harnessConversationID: recorded)
        s.reviewPromptDispatched = true
        return s
    }

    private func launch(
        _ agent: OpenAICodexAgent, _ session: Session, auto: Bool = false,
        route: CodexGatewayArgs.Route? = nil
    ) -> String {
        agent.autoLaunchCommand(
            session: session, worktreePath: cwd, remoteControlEnabled: false,
            autoPermissionMode: auto, telemetryPort: nil, gatewayRoute: route) ?? ""
    }

    @Test func aWorkSessionWithARecordedThreadRelaunchesWithThatID() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd, created: at(1), modified: at(2))
        fx.write(cwd: cwd, source: .internalGuardian, threadSource: "guardian_review", created: at(3), modified: at(30))
        let cmd = launch(agent(fx), session(.work, recorded: own))
        #expect(cmd.hasSuffix("codex -c check_for_update_on_startup=false resume '\(own)' --no-alt-screen\n"))
        #expect(!cmd.contains("--last"))
    }

    @Test func jobAndReviewRestartsResumeByIDWithTheirFlags() {
        let fx = CodexRolloutFixture()
        let own = fx.write(cwd: cwd, created: at(1))
        let job = launch(agent(fx), session(.job), auto: true)
        #expect(job.hasSuffix("resume '\(own)' --no-alt-screen -a never -s workspace-write\n"))
        // The reviewer keys stay root-level, ahead of the subcommand.
        let review = launch(agent(fx, autoReview: true), session(.review), auto: true)
        #expect(review.hasSuffix(
            "codex\(CodexStartupNotices.configOverrides)\(OpenAICodexAgent.autoReviewConfigOverrides) resume '\(own)' --no-alt-screen\n"))
        for cmd in [job, review] { #expect(!cmd.contains("--last")) }
    }

    @Test func noEligibleThreadRelaunchesFreshWithTheSameFlags() {
        let fx = CodexRolloutFixture()
        fx.write(cwd: otherCwd, created: at(1))
        let work = launch(agent(fx), session(.work))
        #expect(work.hasSuffix("codex -c check_for_update_on_startup=false --no-alt-screen\n"))
        let job = launch(agent(fx), session(.job), auto: true)
        #expect(job.hasSuffix("codex -c check_for_update_on_startup=false --no-alt-screen -a never -s workspace-write\n"))
        let review = launch(agent(fx, autoReview: true), session(.review), auto: true)
        #expect(review.hasSuffix("\(OpenAICodexAgent.autoReviewConfigOverrides) --no-alt-screen\n"))
        for cmd in [work, job, review] {
            #expect(!cmd.contains("resume"))
            #expect(!cmd.contains("$(printf"))   // never re-feeds the prompt
        }
    }

    /// A routed launch uses `crow-corveil`, so only threads recorded under it
    /// are resumable, and the gateway overrides stay on the command.
    @Test func routedRestartResumesOnlyACrowCorveilThread() {
        let fx = CodexRolloutFixture()
        let unrouted = fx.write(cwd: cwd, provider: "openai", created: at(1), modified: at(9))
        let route = CodexGatewayArgs.Route(baseURL: "https://gw.example/v1", upstream: "openai_api")
        let fresh = launch(agent(fx), session(.work, recorded: unrouted), route: route)
        #expect(!fresh.contains("resume"))
        #expect(CodexGatewayArgs.commandRequestsKey(fresh))
        let routed = fx.write(cwd: cwd, provider: CodexGatewayArgs.providerID, created: at(2), modified: at(3))
        let resumed = launch(agent(fx), session(.work, recorded: unrouted), route: route)
        #expect(resumed.hasSuffix("resume '\(routed)' --no-alt-screen\n"))
    }

    /// Managers keep CROW-1281/1409 exactly: the recorded id and the
    /// `recorded` provider lookup, never the sessions-dir scan.
    @Test func managerLaunchIsUnchanged() {
        let fx = CodexRolloutFixture()
        fx.write(cwd: cwd, created: at(1))
        let withDir = agent(fx), withoutDir = agent(nil)
        for id in [nil, "thread-abc"] as [String?] {
            let a = withDir.managerLaunchCommand(
                sessionName: "Manager 2", remoteControlEnabled: false, autoPermissionMode: false,
                telemetryPort: nil, conversationID: id)
            let b = withoutDir.managerLaunchCommand(
                sessionName: "Manager 2", remoteControlEnabled: false, autoPermissionMode: false,
                telemetryPort: nil, conversationID: id)
            #expect(a == b)
        }
        #expect(withDir.managerLaunchCommand(
            sessionName: "Manager 2", remoteControlEnabled: false, autoPermissionMode: false,
            telemetryPort: nil, conversationID: "thread-abc").hasSuffix("resume 'thread-abc' --no-alt-screen"))
    }
}
