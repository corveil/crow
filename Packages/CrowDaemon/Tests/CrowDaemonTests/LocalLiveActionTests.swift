import Foundation
import Testing
import CrowCore
import CrowClaude
import CrowEngine
import CrowProvider
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// M-E slice (CROW-581): these handlers answer locally off the services the
/// daemon owns. Reads (`get-pr-status` / `list-sessions-live`) answer from the
/// daemon's own `appState` (PR status populated by its board poll); actions
/// (`mark-issue-done` / `add-merge-label` / `delete-session` / `quick-action`)
/// delegate to the owned IssueTracker / SessionService / AutoRespondCoordinator,
/// and error clearly when that owning service is absent.
///
/// These suites pin the local (no-tmux / no-provider) contract.
@Suite struct LocalLiveReadTests {
    @MainActor
    private func offlineRouter(appState: AppState) -> CommandRouter {
        makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)
    }

    @Test @MainActor func getPRStatusReadsLocalAppStateWhenAppDown() async {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        appState.prStatus[session.id] = PRStatus(
            checksPass: .failing, reviewStatus: .approved, mergeable: .mergeable,
            failedCheckNames: ["build"], headSha: "abc", isOpen: true)

        let resp = await offlineRouter(appState: appState).handle(request: JSONRPCRequest(
            id: 1, method: "get-pr-status", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error == nil)
        #expect(resp.result?["has_pr"]?.boolValue == true)
        #expect(resp.result?["checks"]?.stringValue == "failing")
        #expect(resp.result?["review"]?.stringValue == "approved")
        #expect(resp.result?["merge"]?.stringValue == "mergeable")
        #expect(resp.result?["is_open"]?.boolValue == true)
        #expect(resp.result?["failed_checks"]?.arrayValue?.first?.stringValue == "build")
    }

    @Test @MainActor func getPRStatusReturnsNoPRWhenUnknown() async {
        let resp = await offlineRouter(appState: AppState()).handle(request: JSONRPCRequest(
            id: 1, method: "get-pr-status", params: ["session_id": .string(UUID().uuidString)]))
        #expect(resp.error == nil)
        #expect(resp.result?["has_pr"]?.boolValue == false)
    }

    @Test @MainActor func getPRStatusRejectsMissingSessionID() async {
        let resp = await offlineRouter(appState: AppState())
            .handle(request: JSONRPCRequest(id: 1, method: "get-pr-status"))
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }

    @Test @MainActor func listSessionsLiveBuildsMapFromLocalAppState() async {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        appState.prStatus[session.id] = PRStatus(
            checksPass: .passing, reviewStatus: .reviewRequired, mergeable: .mergeable,
            failedCheckNames: [], headSha: "abc", isOpen: true)
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "PR #7", url: "https://github.com/acme/api/pull/7", linkType: .pr)]
        // Remote-control active = a session terminal launched with --rc.
        let term = SessionTerminal(sessionID: session.id, name: "agent", cwd: "/tmp", isManaged: true)
        appState.terminals[session.id] = [term]
        appState.remoteControlActiveTerminals.insert(term.id)

        let resp = await offlineRouter(appState: appState)
            .handle(request: JSONRPCRequest(id: 1, method: "list-sessions-live"))
        #expect(resp.error == nil)
        let entry = resp.result?["sessions"]?.objectValue?[session.id.uuidString]?.objectValue
        #expect(entry?["remote_control_available"]?.boolValue == true)   // claudeCode supports RC
        #expect(entry?["remote_control_active"]?.boolValue == true)
        #expect(entry?["pr"]?.objectValue?["has_pr"]?.boolValue == true)
        #expect(entry?["pr"]?.objectValue?["review"]?.stringValue == "reviewRequired")
        #expect(entry?["pr_link"]?.objectValue?["url"]?.stringValue == "https://github.com/acme/api/pull/7")
    }

    @Test @MainActor func listSessionsLiveReportsNoPRWhenUnknown() async {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        let resp = await offlineRouter(appState: appState)
            .handle(request: JSONRPCRequest(id: 1, method: "list-sessions-live"))
        let entry = resp.result?["sessions"]?.objectValue?[session.id.uuidString]?.objectValue
        #expect(entry?["pr"]?.objectValue?["has_pr"]?.boolValue == false)
        #expect(entry?["remote_control_active"]?.boolValue == false)
    }
}

/// App-down local paths for the four action handlers. Where invoking the real
/// engine method would hit a provider CLI / disk teardown, we assert the guard
/// precedence instead (owning-service-nil → applicationError; service-present →
/// param validation is reached) — the underlying behavior is already covered by
/// the CrowEngine tests that own IssueTracker/SessionService.
@Suite struct LocalLiveActionTests {
    @MainActor
    private func router(
        appState: AppState = AppState(),
        tracker: IssueTracker? = nil,
        sessionService: SessionService? = nil,
        autoRespond: AutoRespondCoordinator? = nil,
        jobScheduler: JobScheduler? = nil
    ) -> CommandRouter {
        makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil,
            tracker: tracker, sessionService: sessionService, autoRespond: autoRespond,
            jobScheduler: jobScheduler)
    }

    // MARK: mark-in-review / mark-issue-done / add-merge-label

    @Test @MainActor func ticketActionsErrorWithoutTracker() async {
        for method in ["mark-in-review", "mark-issue-done", "add-merge-label", "retry-auto-merge"] {
            let resp = await router().handle(request: JSONRPCRequest(
                id: 1, method: method, params: ["session_id": .string(UUID().uuidString)]))
            #expect(resp.error?.code == RPCErrorCode.applicationError, "\(method) needs a tracker when app down")
        }
    }

    @Test @MainActor func ticketActionsReachLocalPathAndValidateParams() async {
        // Tracker present → the local path is entered; a missing session_id is
        // then a param error (proves we didn't stop at the tracker guard).
        let appState = AppState()
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())
        for method in ["mark-in-review", "mark-issue-done", "add-merge-label", "retry-auto-merge"] {
            let resp = await router(appState: appState, tracker: tracker)
                .handle(request: JSONRPCRequest(id: 1, method: method))
            #expect(resp.error?.code == RPCErrorCode.invalidParams, "\(method) should validate params locally")
        }
    }

    /// #816: `IssueTracker.markIssueDone` / `addMergeLabel` throw
    /// `SessionActionError` on an unmet precondition or a failed provider call,
    /// and the handler maps that to `applicationError`. #876 moved
    /// `markInReview` into the same contract. The web UI enforces the same rules
    /// by hiding the menu items; `crow` can't, so the CLI would otherwise print
    /// `{"ok":true}` for a call that did nothing. These pin the mapping at the
    /// router boundary; the per-case guards are covered by CrowEngine's
    /// `SessionActionReportingTests`.
    @Test @MainActor func ticketActionsRejectUnknownSession() async {
        let appState = AppState()
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())
        for method in ["mark-in-review", "mark-issue-done", "add-merge-label", "retry-auto-merge"] {
            let resp = await router(appState: appState, tracker: tracker).handle(request: JSONRPCRequest(
                id: 1, method: method, params: ["session_id": .string(UUID().uuidString)]))
            #expect(resp.error?.code == RPCErrorCode.applicationError, "\(method) on an unknown session")
        }
    }

    @Test @MainActor func markIssueDoneRequiresLinkedTicket() async {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())

        let resp = await router(appState: appState, tracker: tracker).handle(request: JSONRPCRequest(
            id: 1, method: "mark-issue-done", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
    }

    @Test @MainActor func addMergeLabelRequiresLinkedPR() async {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        // A ticket link is not a PR link — the guard must still reject.
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "Issue",
            url: "https://github.com/corveil/crow/issues/816", linkType: .ticket)]
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())

        let resp = await router(appState: appState, tracker: tracker).handle(request: JSONRPCRequest(
            id: 1, method: "add-merge-label", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
    }

    /// CROW-1793: `retry-auto-merge` reports its preconditions as errors, and
    /// its MCP mode runs the `sessions:status` guards before the tracker.
    @Test @MainActor func retryAutoMergeRequiresLinkedPR() async {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())

        let resp = await router(appState: appState, tracker: tracker).handle(request: JSONRPCRequest(
            id: 1, method: "retry-auto-merge", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
        #expect(resp.error?.message.contains("needs a linked PR") == true)
    }

    @Test @MainActor func retryAutoMergeMCPModeHonoursTheOptOut() async {
        let appState = AppState()
        var session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        session.mcpWritesBlocked = true
        appState.sessions = [session]
        appState.links[session.id] = [SessionLink(
            sessionID: session.id, label: "PR", url: "https://git.example.invalid/o/r/pull/1", linkType: .pr)]
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())
        let origin = MCPWriteOrigin(caller: .stdio, tool: "retry_auto_merge")

        let resp = await router(appState: appState, tracker: tracker).handle(request: JSONRPCRequest(
            id: 1, method: "retry-auto-merge", params: [
                "session_id": .string(session.id.uuidString), MCPWriteOrigin.paramKey: origin.json,
            ]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
        #expect(resp.error?.message.contains("blocked MCP writes") == true)
    }

    @Test @MainActor func retryAutoMergeReturnsAReceipt() async {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        // Not github.com: the targeted fetch skips it, so the test stays offline.
        let url = "https://git.example.invalid/o/r/pull/1"
        appState.links[session.id] = [SessionLink(sessionID: session.id, label: "PR", url: url, linkType: .pr)]
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())
        tracker.autoMergeWatcherEnabledProvider = { true }

        let resp = await router(appState: appState, tracker: tracker).handle(request: JSONRPCRequest(
            id: 1, method: "retry-auto-merge", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error == nil)
        #expect(resp.result?["ok"]?.boolValue == true)
        #expect(resp.result?["pr_url"]?.stringValue == url)
        // Nothing was latched; clearing the latches themselves is covered by
        // CrowEngine's `AutoMergeRetryTests`, which can reach them.
        #expect(resp.result?["cleared"] == .array([]))
        #expect(resp.result?["dispatch"]?.stringValue == "none")
        #expect(resp.result?["warning"] == nil)
    }

    // MARK: delete-session

    @Test @MainActor func deleteSessionErrorsWithoutSessionService() async {
        let resp = await router().handle(request: JSONRPCRequest(
            id: 1, method: "delete-session", params: ["session_id": .string(UUID().uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
    }

    @Test @MainActor func deleteSessionRejectsManagerSession() async {
        let appState = AppState()
        let service = SessionService(
            store: JSONStore.temporary(), appState: appState,
            providerManager: ProviderManager(), hostBridge: NoopHostBridge())
        let resp = await router(appState: appState, sessionService: service).handle(request: JSONRPCRequest(
            id: 1, method: "delete-session",
            params: ["session_id": .string(AppState.managerSessionID.uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
        #expect(resp.error?.message == "Cannot delete manager session")
    }

    /// The folder can't be removed, so the session stays. The caller hears why
    /// instead of `deleted: true`.
    @Test @MainActor func deleteSessionReportsAFailedCleanUp() async throws {
        guard getuid() != 0 else { return } // root ignores folder permissions
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-delete-\(UUID().uuidString)")
        let clone = base.appendingPathComponent("crow-reviews/repo-pr-1")
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
        let parent = clone.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent)
            try? FileManager.default.removeItem(at: base)
        }
        let appState = AppState()
        let session = Session(name: "__TEST__FailedDelete", kind: .review)
        appState.sessions = [session]
        appState.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "repo", repoPath: clone.path, worktreePath: clone.path, branch: "feature/x")]
        let service = SessionService(
            store: JSONStore.temporary(), appState: appState,
            providerManager: ProviderManager(), hostBridge: NoopHostBridge())
        service.managerDevRoot = { nil }
        let request = JSONRPCRequest(
            id: 1, method: "delete-session", params: ["session_id": .string(session.id.uuidString)])

        let failed = await router(appState: appState, sessionService: service).handle(request: request)
        #expect(failed.result?["deleted"] == nil)
        #expect(failed.error?.message.hasPrefix("The session was not deleted: Failed to remove review clone") == true)
        #expect(appState.sessions.count == 1)

        appState.sessionDeletionError = [:]
        appState.isDeletingSession[session.id] = true
        let second = await router(appState: appState, sessionService: service).handle(request: request)
        #expect(second.error?.message == "The session is already being deleted")

        appState.isDeletingSession = [:]
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent)
        let done = await router(appState: appState, sessionService: service).handle(request: request)
        #expect(done.result?["deleted"]?.boolValue == true)
        #expect(appState.sessions.isEmpty)
    }

    // MARK: run-job

    @Test @MainActor func runJobErrorsWithoutScheduler() async {
        // No local JobScheduler (no tmux) → applicationError.
        let resp = await router().handle(request: JSONRPCRequest(
            id: 1, method: "run-job", params: ["job_id": .string(UUID().uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
    }

    @Test @MainActor func runJobReachesLocalPathAndValidatesJobID() async {
        // Scheduler present → the local path is entered; a missing job_id is then a
        // param error (proves we didn't stop at the scheduler guard).
        let appState = AppState()
        let service = SessionService(
            store: JSONStore.temporary(), appState: appState,
            providerManager: ProviderManager(), hostBridge: NoopHostBridge())
        let scheduler = JobScheduler(appState: appState, sessionService: service)
        let resp = await router(appState: appState, jobScheduler: scheduler)
            .handle(request: JSONRPCRequest(id: 1, method: "run-job"))
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }

    // MARK: get-state

    @Test @MainActor func getStateReturnsDecodableSnapshotOfLocalAppState() async throws {
        let appState = AppState()
        let sid = UUID(), tid = UUID()
        appState.sessions = [Session(id: sid, name: "feat", kind: .work)]
        appState.terminals[sid] = [SessionTerminal(
            id: tid, sessionID: sid, name: "Claude Code", cwd: "/tmp",
            command: nil, isManaged: true, tmuxBinding: nil)]
        appState.terminalReadiness[tid] = .agentLaunched

        let resp = await router(appState: appState)
            .handle(request: JSONRPCRequest(id: 1, method: "get-state"))
        #expect(resp.error == nil)

        // The whole result IS a DaemonStateSnapshot — a client decodes it directly.
        let result = try #require(resp.result)
        let data = try JSONEncoder().encode(result)
        let snap = try JSONDecoder().decode(DaemonStateSnapshot.self, from: data)
        #expect(snap.sessions.map(\.id) == [sid])
        #expect(snap.terminals.map(\.id) == [tid])
        #expect(snap.terminalReadiness[tid.uuidString] == .agentLaunched)
    }

    // MARK: terminal-surface ops

    @Test @MainActor func terminalOpsErrorWithoutSessionService() async {
        let cases: [(String, [String: JSONValue])] = [
            ("rename-terminal", ["session_id": .string(UUID().uuidString),
                                 "terminal_id": .string(UUID().uuidString), "name": .string("x")]),
            ("launch-agent", ["terminal_id": .string(UUID().uuidString)]),
            ("retry-readiness", ["terminal_id": .string(UUID().uuidString)]),
            ("restart-manager", [:]),
            ("restart-tmux-server", [:]),
            ("reload-tmux-config", [:]),
        ]
        for (method, params) in cases {
            let resp = await router().handle(request: JSONRPCRequest(id: 1, method: method, params: params))
            #expect(resp.error?.code == RPCErrorCode.applicationError, "\(method) needs a SessionService when app down")
        }
    }

    @Test @MainActor func terminalOpsValidateParamsBeforeService() async {
        // Param validation runs before the service guard → missing ids are a
        // param error even with no SessionService.
        for method in ["rename-terminal", "launch-agent", "retry-readiness"] {
            let resp = await router().handle(request: JSONRPCRequest(id: 1, method: method))
            #expect(resp.error?.code == RPCErrorCode.invalidParams, "\(method) should validate params")
        }
    }

    // MARK: quick-action

    @Test @MainActor func quickActionErrorsWithoutCoordinator() async {
        let resp = await router().handle(request: JSONRPCRequest(
            id: 1, method: "quick-action",
            params: ["session_id": .string(UUID().uuidString), "action": .string("mergePR")]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
    }

    @Test @MainActor func quickActionValidatesActionWhenCoordinatorPresent() async {
        let appState = AppState()
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() })
        let resp = await router(appState: appState, autoRespond: coordinator).handle(request: JSONRPCRequest(
            id: 1, method: "quick-action", params: ["session_id": .string(UUID().uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.invalidParams)   // missing/invalid action
    }

    @Test @MainActor func quickActionReportsSkipWhenNoManagedTerminal() async {
        // No managed terminal → dispatchManual skips; the handler must report that
        // faithfully as dispatched:false + a reason, not a false "dispatched" (#730).
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() })
        let resp = await router(appState: appState, autoRespond: coordinator).handle(request: JSONRPCRequest(
            id: 1, method: "quick-action",
            params: ["session_id": .string(session.id.uuidString), "action": .string("fixChecks")]))
        #expect(resp.error == nil)
        #expect(resp.result?["dispatched"]?.boolValue == false)
        #expect(resp.result?["reason"]?.stringValue?.isEmpty == false)
        #expect(resp.result?["action"]?.stringValue == "fixChecks")
    }

    /// crow#1812: `crow quick-action` run inside a Crow session passes its
    /// id as `from_session`; anything but a UUID is refused before dispatch.
    @Test @MainActor func quickActionValidatesFromSession() async {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() })
        let r = router(appState: appState, autoRespond: coordinator)
        let bad = await r.handle(request: JSONRPCRequest(
            id: 1, method: "quick-action",
            params: ["session_id": .string(session.id.uuidString), "action": .string("fixChecks"),
                     "from_session": .string("manager")]))
        #expect(bad.error?.code == RPCErrorCode.invalidParams)
        let good = await r.handle(request: JSONRPCRequest(
            id: 2, method: "quick-action",
            params: ["session_id": .string(session.id.uuidString), "action": .string("fixChecks"),
                     "from_session": .string(UUID().uuidString)]))
        #expect(good.error == nil)
        #expect(good.result?["dispatched"]?.boolValue == false, "no managed terminal: skipped as before")
    }

    // MARK: quick-action mergePR merges through the daemon (CROW-1598)

    /// Answers the merge snapshot query with a green PR and records argv. No
    /// `gh` runs.
    final class GreenPRHost: ShellRunner, @unchecked Sendable {
        static let head = "abc1234def5678abc1234def5678abc1234def56"
        var calls: [[String]] = []
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            calls.append(args)
            guard args.starts(with: ["gh", "api", "graphql"]) else { return "" }
            return """
            {"data":{"repository":{"squashMergeAllowed":true,"mergeCommitAllowed":true,"rebaseMergeAllowed":false,
              "pullRequest":{"number":7,"url":"https://github.com/acme/api/pull/7","state":"OPEN","isDraft":false,
                "mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"APPROVED",
                "headRefName":"feature/x","headRefOid":"\(Self.head)","statusCheckRollup":{"state":"SUCCESS"}}}}}
            """
        }
    }

    @MainActor
    private func mergeFixture(provider: Provider? = nil, prLink: Bool = true)
        -> (AppState, Session, GreenPRHost, AutoRespondCoordinator) {
        let appState = AppState()
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode, provider: provider)
        appState.sessions = [session]
        if prLink {
            appState.links[session.id] = [SessionLink(
                sessionID: session.id, label: "PR #7", url: "https://github.com/acme/api/pull/7", linkType: .pr)]
        }
        let host = GreenPRHost()
        let coordinator = AutoRespondCoordinator(
            appState: appState, providerManager: ProviderManager(shellRunner: host),
            settingsProvider: { AutoRespondSettings() })
        return (appState, session, host, coordinator)
    }

    @Test @MainActor func quickActionMergePRMergesWithNoTerminal() async {
        let (appState, session, host, coordinator) = mergeFixture()
        let resp = await router(appState: appState, autoRespond: coordinator).handle(request: JSONRPCRequest(
            id: 1, method: "quick-action",
            params: ["session_id": .string(session.id.uuidString), "action": .string("mergePR"),
                     "head_sha": .string(GreenPRHost.head)]))
        #expect(resp.error == nil)
        #expect(resp.result?["direct"]?.boolValue == true)
        #expect(resp.result?["result"]?.stringValue == "merged")
        #expect(resp.result?["merged"]?.boolValue == true)
        #expect(resp.result?["dispatched"]?.boolValue == true)
        #expect(resp.result?["method"]?.stringValue == "squash")
        #expect(resp.result?["agent_notified"]?.boolValue == false)
        let merge = host.calls.first { $0.starts(with: ["gh", "pr", "merge"]) }
        #expect(merge?.suffix(2) == ["--match-head-commit", GreenPRHost.head])
        #expect(merge?.contains("--admin") == false)
        #expect(coordinator.held[session.id] == nil)
    }

    /// CROW-1602: a client that didn't make the click (a reload, a second
    /// tab, a phone) reads `list-sessions-live` and must see the PR merged
    /// straight away, not a live Merge PR until the next board poll.
    @Test @MainActor func quickActionMergePRShowsMergedToAFreshRead() async {
        let (appState, session, _, coordinator) = mergeFixture()
        appState.prStatus[session.id] = PRStatus(
            checksPass: .passing, reviewStatus: .approved, mergeable: .mergeable, headSha: GreenPRHost.head)
        final class Pushes { var count = 0 }
        let pushes = Pushes()
        coordinator.onPRStatusChanged = { pushes.count += 1 }
        let r = router(appState: appState, autoRespond: coordinator)

        let resp = await r.handle(request: JSONRPCRequest(
            id: 1, method: "quick-action",
            params: ["session_id": .string(session.id.uuidString), "action": .string("mergePR"),
                     "head_sha": .string(GreenPRHost.head)]))
        #expect(resp.result?["merged"]?.boolValue == true)

        let live = await r.handle(request: JSONRPCRequest(id: 2, method: "list-sessions-live"))
        let pr = live.result?["sessions"]?.objectValue?[session.id.uuidString]?.objectValue?["pr"]?.objectValue
        #expect(pr?["is_merged"]?.boolValue == true)
        #expect(pr?["ready_to_merge"]?.boolValue == false)
        #expect(pushes.count == 1, "open clients get a `changed` push")
    }

    @Test @MainActor func quickActionMergePRRefusesAStaleHead() async {
        let (appState, session, host, coordinator) = mergeFixture()
        let resp = await router(appState: appState, autoRespond: coordinator).handle(request: JSONRPCRequest(
            id: 1, method: "quick-action",
            params: ["session_id": .string(session.id.uuidString), "action": .string("mergePR"),
                     "head_sha": .string("0123456789abcdef")]))
        #expect(resp.result?["result"]?.stringValue == "refused")
        #expect(resp.result?["gate"]?.stringValue == "head-changed")
        #expect(resp.result?["dispatched"]?.boolValue == false)
        #expect(resp.result?["can_ask_agent"]?.boolValue == false)
        #expect(!host.calls.contains { $0.starts(with: ["gh", "pr", "merge"]) })
    }

    @Test @MainActor func quickActionMergePRAcceptsAnAbbreviatedHead() async {
        let (appState, session, host, coordinator) = mergeFixture()
        let resp = await router(appState: appState, autoRespond: coordinator).handle(request: JSONRPCRequest(
            id: 1, method: "quick-action",
            params: ["session_id": .string(session.id.uuidString), "action": .string("mergePR"),
                     "head_sha": .string(String(GreenPRHost.head.prefix(12)))]))
        #expect(resp.result?["result"]?.stringValue == "merged")
        let merge = host.calls.first { $0.starts(with: ["gh", "pr", "merge"]) }
        #expect(merge?.suffix(2) == ["--match-head-commit", GreenPRHost.head], "pins the full head")
    }

    @Test @MainActor func quickActionMergePRRejectsAMalformedHead() async {
        for bad in ["abc12", "--admin", "not-a-sha"] {
            let (appState, session, host, coordinator) = mergeFixture()
            let resp = await router(appState: appState, autoRespond: coordinator).handle(request: JSONRPCRequest(
                id: 1, method: "quick-action",
                params: ["session_id": .string(session.id.uuidString), "action": .string("mergePR"),
                         "head_sha": .string(bad)]))
            #expect(resp.error?.code == RPCErrorCode.invalidParams, "\(bad)")
            #expect(host.calls.isEmpty, "\(bad)")
        }
    }

    @Test @MainActor func quickActionMergePRWithoutPRLinkSaysSo() async {
        let (appState, session, host, coordinator) = mergeFixture(prLink: false)
        let resp = await router(appState: appState, autoRespond: coordinator).handle(request: JSONRPCRequest(
            id: 1, method: "quick-action",
            params: ["session_id": .string(session.id.uuidString), "action": .string("mergePR")]))
        #expect(resp.result?["direct"]?.boolValue == true)
        #expect(resp.result?["result"]?.stringValue == "no_pr_link")
        #expect(resp.result?["dispatched"]?.boolValue == false)
        #expect(resp.result?["reason"]?.stringValue?.isEmpty == false)
        #expect(host.calls.isEmpty)
    }

    @Test @MainActor func quickActionMergePRViaAgentAndGitLabTakeThePromptPath() async {
        // `via_agent` (the web's "Ask agent to merge") and a GitLab session
        // both go through dispatchManual: no terminal → the #730 skip, and no
        // host call at all.
        for (provider, viaAgent) in [(Provider?.none, true), (Provider.gitlab, false)] {
            let (appState, session, host, coordinator) = mergeFixture(provider: provider)
            var params: [String: JSONValue] = [
                "session_id": .string(session.id.uuidString), "action": .string("mergePR"),
            ]
            if viaAgent { params["via_agent"] = .bool(true) }
            let resp = await router(appState: appState, autoRespond: coordinator).handle(request: JSONRPCRequest(
                id: 1, method: "quick-action", params: params))
            #expect(resp.error == nil)
            #expect(resp.result?["direct"] == nil)
            #expect(resp.result?["dispatched"]?.boolValue == false)
            #expect(resp.result?["reason"]?.stringValue == QuickActionDispatchResult.noManagedTerminal.skipReason)
            #expect(host.calls.isEmpty)
        }
    }

    @Test func quickActionMergeJSONShapes() {
        let refused = quickActionMergeJSON(.refused(gate: .notClean, reason: "blocked"))
        #expect(refused["result"]?.stringValue == "refused")
        #expect(refused["gate"]?.stringValue == "not-clean")
        #expect(refused["can_ask_agent"]?.boolValue == true)
        let updating = quickActionMergeJSON(.branchUpdating(prNumber: 7))
        #expect(updating["result"]?.stringValue == "branch_updating")
        #expect(updating["dispatched"]?.boolValue == false)
        #expect(updating["reason"]?.stringValue?.contains("Merge again once its checks pass") == true)
        let onTrain = quickActionMergeJSON(.onTrain(prNumber: 7, next: "Crow merges it"))
        #expect(onTrain["result"]?.stringValue == "on_train")
        #expect(onTrain["dispatched"]?.boolValue == false && onTrain["can_ask_agent"]?.boolValue == false)
        #expect(onTrain["reason"]?.stringValue == "PR #7 is at the front of the merge train. Crow merges it.")
        let offTrain = quickActionMergeJSON(.refusedByTrain(gate: .draft, reason: "it is a draft"))
        #expect(offTrain["result"]?.stringValue == "refused" && offTrain["gate"]?.stringValue == "draft")
        #expect(offTrain["can_ask_agent"]?.boolValue == false)
        let failed = quickActionMergeJSON(.failed(reason: "boom"))
        #expect(failed["result"]?.stringValue == "merge_failed")
        #expect(failed["reason"]?.stringValue == "boom")
        #expect(failed["can_ask_agent"]?.boolValue == true)
    }

    @Test func prStatusJSONCarriesTheHeadSha() {
        let pr = PRStatus(checksPass: .passing, reviewStatus: .approved, mergeable: .mergeable,
                          headSha: "abc1234", isOpen: true)
        #expect(prStatusJSON(pr)["head_sha"]?.stringValue == "abc1234")
        let unknown = PRStatus(checksPass: .passing, reviewStatus: .approved, mergeable: .mergeable, isOpen: true)
        #expect(prStatusJSON(unknown)["head_sha"] == .null)
    }
}

/// CROW-722: `list-sessions-live` carries a per-session analytics strip resolved
/// server-side (live hook aggregate → durable snapshot). These pin the resolution
/// branch the DTO's own tests don't reach — the empty-state omission, the Manager
/// current-week window (CROW-1439), and that `CrowDaemon.reseed` mirrors persisted snapshots so a
/// session that completed before this daemon process started still renders its
/// strip (the snapshot half was dead before #736's reseed fix).
@Suite struct SessionAnalyticsStripLiveTests {
    @MainActor
    private func router(appState: AppState, store: JSONStore) -> CommandRouter {
        makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)
    }

    private func snapshot(for id: UUID, cost: Double = 2.5) -> SessionAnalyticsSnapshot {
        SessionAnalyticsSnapshot(
            sessionID: id, endedAt: Date(), status: .completed,
            analytics: SessionAnalytics(totalCost: cost, inputTokens: 40, outputTokens: 60, toolCallCount: 9),
            wallClockDurationSeconds: 7200)
    }

    /// JSONValue decodes whole-number Doubles as `.int` (Int is tried first), so
    /// read numbers as int-or-double rather than pinning the case.
    private func num(_ v: JSONValue?) -> Double? {
        v?.doubleValue ?? v?.intValue.map(Double.init)
    }

    @Test @MainActor func reseedMirrorsSnapshotsSoStripRendersAfterRestart() async {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        // A session that completed before this daemon started: its snapshot lives
        // in store.json, but a fresh appState is empty until reseed mirrors it.
        // Sentinel fixture name (#764): if this ever reached a real store despite
        // the guardrail, the stray record names itself as test data instead of
        // masquerading as corruption (the lone survivor here was named "s").
        let session = Session(name: "__TEST__SessionAnalyticsStrip", kind: .work, agentKind: .claudeCode)
        let store = JSONStore.temporary()
        store.mutate { data in
            data.sessions = [session]
            data.analyticsSnapshots = [session.id.uuidString: snapshot(for: session.id)]
        }
        let appState = AppState()
        CrowDaemon.reseed(appState, from: store)
        #expect(appState.analyticsSnapshots[session.id.uuidString] != nil)

        let resp = await router(appState: appState, store: store)
            .handle(request: JSONRPCRequest(id: 1, method: "list-sessions-live"))
        let a = resp.result?["sessions"]?.objectValue?[session.id.uuidString]?.objectValue?["analytics"]?.objectValue
        #expect(a?["source"]?.stringValue == "snapshot")
        #expect(num(a?["totalCost"]) == 2.5)
        #expect(num(a?["totalTokens"]) == 100) // 40 + 60
        #expect(num(a?["toolCallCount"]) == 9)
        #expect(num(a?["wallClockDurationSeconds"]) == 7200)
    }

    /// The branch #772 made reachable: until the daemon ran the OTLP receiver,
    /// nothing ever wrote `hookState.analytics`, so an OPEN session could never
    /// render the strip no matter how much telemetry it produced.
    @Test @MainActor func liveHookAggregateRendersForAnOpenSession() async {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let session = Session(name: "__TEST__SessionAnalyticsStripLive", kind: .work, agentKind: .claudeCode)
        let appState = AppState()
        appState.sessions = [session]
        appState.hookState(for: session.id).analytics = SessionAnalytics(
            totalCost: 1.25, inputTokens: 10, outputTokens: 20, toolCallCount: 4, apiErrorCount: 2)

        let resp = await router(appState: appState, store: JSONStore.temporary())
            .handle(request: JSONRPCRequest(id: 1, method: "list-sessions-live"))
        let a = resp.result?["sessions"]?.objectValue?[session.id.uuidString]?.objectValue?["analytics"]?.objectValue
        #expect(a?["source"]?.stringValue == "live")
        #expect(num(a?["totalCost"]) == 1.25)
        #expect(num(a?["totalTokens"]) == 30) // 10 + 20
        #expect(num(a?["toolCallCount"]) == 4)
        #expect(num(a?["apiErrorCount"]) == 2)
    }

    /// A live aggregate wins over a stale snapshot — a completed session that was
    /// reopened keeps updating instead of freezing at its end-of-session numbers.
    @Test @MainActor func liveAggregateWinsOverSnapshot() async {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let session = Session(name: "__TEST__SessionAnalyticsStripBoth", kind: .work, agentKind: .claudeCode)
        let appState = AppState()
        appState.sessions = [session]
        appState.analyticsSnapshots[session.id.uuidString] = snapshot(for: session.id, cost: 2.5)
        appState.hookState(for: session.id).analytics = SessionAnalytics(totalCost: 9.75)

        let resp = await router(appState: appState, store: JSONStore.temporary())
            .handle(request: JSONRPCRequest(id: 1, method: "list-sessions-live"))
        let a = resp.result?["sessions"]?.objectValue?[session.id.uuidString]?.objectValue?["analytics"]?.objectValue
        #expect(a?["source"]?.stringValue == "live")
        #expect(num(a?["totalCost"]) == 9.75)
    }

    /// crow#1812: a deleted session's attention snapshot lives only in
    /// store.json. `reseed` mirrors it, so after a restart the Attention card
    /// still counts the PR it merged.
    @Test @MainActor func reseedSurfacesAttentionSnapshotsOnScorecard() async throws {
        let sessionID = UUID()
        var record = SessionAttention(kickoffAt: Date().addingTimeInterval(-3600))
        record.addTouch(.answer, viaMCP: false, at: Date().addingTimeInterval(-1800))
        let snapshot = SessionAttentionSnapshot(
            sessionID: sessionID, kind: .work, agentRuntime: .sdk, capturedAt: Date(), attention: record)
        let store = JSONStore.temporary()
        store.mutate { $0.attentionSnapshots = [sessionID.uuidString: snapshot] }

        let appState = AppState()
        CrowDaemon.reseed(appState, from: store)
        #expect(appState.attentionSnapshots[sessionID.uuidString] == snapshot)

        let mergedAt = Date().addingTimeInterval(-1)
        appState.prAttributions["https://github.com/o/r/pull/1"] = PRSessionAttribution(
            prURL: "https://github.com/o/r/pull/1", repoNameWithOwner: "o/r", prNumber: 1, sessionIDs: [sessionID],
            state: "MERGED", mergedAt: mergedAt, firstSeenAt: mergedAt, updatedAt: mergedAt)
        let resp = await router(appState: appState, store: store)
            .handle(request: JSONRPCRequest(id: 1, method: "get-scorecard"))
        let attention = try #require(resp.result?["attention"]?.objectValue)
        let week = try #require(attention["weeks"]?.arrayValue?.last?.objectValue)
        #expect(week["merged"]?.intValue == 1)
        #expect(week["merged_untouched"]?.intValue == 0)
        #expect(num(week["touches_per_merged_pr_median"]) == 1)
        #expect(week["no_merges"]?.boolValue == false)
        #expect(attention["coverage"]?.stringValue?.hasPrefix("SDK sessions only") == true)
    }

    @Test @MainActor func reseedSurfacesPersistedManagerWeeksOnScorecard() async {
        // #767: the ungraded Manager rollups persist in store.json, but a fresh
        // crowd appState is empty until reseed mirrors them — `hydrateState`
        // (the app's fuller restore) never runs here, and the detached launch
        // rebuild may not have run (or never runs when telemetry is off). Without
        // the reseed mirror, `get-scorecard` reads an empty `managerUsageWeekly`
        // and the persisted weeks stay invisible — the #745 empty-state bug.
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let weekStart = Date(timeIntervalSince1970: 1_752_364_800) // Mon 2026-07-13 UTC
        let rollup = ManagerWeeklyUsage(
            weekStart: weekStart,
            analytics: SessionAnalytics(totalCost: 4.25, inputTokens: 900, promptCount: 7))
        let store = JSONStore.temporary()
        store.mutate { $0.managerUsageWeekly = ["2026-07-13": rollup] }

        let appState = AppState()
        CrowDaemon.reseed(appState, from: store)
        #expect(appState.managerUsageWeekly["2026-07-13"] == rollup)

        // …and it reaches the wire the web reads.
        let resp = await router(appState: appState, store: store)
            .handle(request: JSONRPCRequest(id: 1, method: "get-scorecard"))
        let weeks = resp.result?["managerWeeks"]?.arrayValue
        #expect(weeks?.count == 1)
        let week = weeks?.first?.objectValue
        #expect(week?["promptCount"]?.intValue == 7)
        #expect(num(week?["totalCost"]) == 4.25)
    }

    @Test @MainActor func omitsAnalyticsWhenNoLiveOrSnapshot() async {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        let appState = AppState()
        appState.sessions = [session]
        let resp = await router(appState: appState, store: JSONStore.temporary())
            .handle(request: JSONRPCRequest(id: 1, method: "list-sessions-live"))
        let entry = resp.result?["sessions"]?.objectValue?[session.id.uuidString]?.objectValue
        #expect(entry != nil)
        #expect(entry?["analytics"] == nil) // absence IS the empty state
    }

    /// CROW-1439: a Manager's strip is its current ISO-week rollup — the
    /// Scorecard's own row — labeled by `weekStartMillis`, never a lifetime
    /// live aggregate or a snapshot.
    @Test @MainActor func managerShowsItsCurrentWeekRollup() async {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let manager = Session(name: "m", kind: .manager, agentKind: .claudeCode)
        let appState = AppState()
        appState.sessions = [manager]
        // Neither of these is a Manager's number: a stray snapshot, and a
        // lifetime aggregate left in the hook state.
        appState.analyticsSnapshots[manager.id.uuidString] = snapshot(for: manager.id, cost: 99)
        appState.hookState(for: manager.id).analytics = SessionAnalytics(totalCost: 88)
        let calendar = ManagerWeeklyUsage.weekCalendar()
        let week = ManagerWeeklyUsage.week(containing: Date(), calendar: calendar)!
        let key = ManagerWeeklyUsage.storeKey(weekStart: week.start, sessionID: manager.id, calendar: calendar)
        appState.managerUsageWeekly[key] = ManagerWeeklyUsage(
            weekStart: week.start,
            analytics: SessionAnalytics(totalCost: 3.25, inputTokens: 70, outputTokens: 30, toolCallCount: 5),
            sessionID: manager.id, compactionCount: 2)

        let resp = await router(appState: appState, store: JSONStore.temporary())
            .handle(request: JSONRPCRequest(id: 1, method: "list-sessions-live"))
        let a = resp.result?["sessions"]?.objectValue?[manager.id.uuidString]?.objectValue?["analytics"]?.objectValue
        #expect(a?["source"]?.stringValue == "week")
        #expect(num(a?["totalCost"]) == 3.25)
        #expect(num(a?["totalTokens"]) == 100)
        #expect(num(a?["weekStartMillis"]) == week.start.timeIntervalSince1970 * 1000)
        #expect(num(a?["compactionCount"]) == 2)
        #expect(a?["wallClockDurationSeconds"] == nil)

        // …and it is the same row get-scorecard reports for this Manager.
        let card = await router(appState: appState, store: JSONStore.temporary())
            .handle(request: JSONRPCRequest(id: 2, method: "get-scorecard"))
        let row = card.result?["managerWeeks"]?.arrayValue?.first?.objectValue
        #expect(num(row?["totalCost"]) == num(a?["totalCost"]))
    }

    /// No current-week row (telemetry off, a fresh week, or last week's row
    /// only) → no strip, even with a snapshot or a lifetime aggregate around.
    @Test @MainActor func managerWithoutACurrentWeekHasNoStrip() async {
        AgentRegistry.shared.register(ClaudeCodeAgent())
        let manager = Session(name: "m", kind: .manager, agentKind: .claudeCode)
        let appState = AppState()
        appState.sessions = [manager]
        appState.analyticsSnapshots[manager.id.uuidString] = snapshot(for: manager.id)
        appState.hookState(for: manager.id).analytics = SessionAnalytics(totalCost: 88)
        let calendar = ManagerWeeklyUsage.weekCalendar()
        let thisWeek = ManagerWeeklyUsage.week(containing: Date(), calendar: calendar)!
        let lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: thisWeek.start)!
        let key = ManagerWeeklyUsage.storeKey(weekStart: lastWeek, sessionID: manager.id, calendar: calendar)
        appState.managerUsageWeekly[key] = ManagerWeeklyUsage(
            weekStart: lastWeek, analytics: SessionAnalytics(totalCost: 7), sessionID: manager.id)

        let resp = await router(appState: appState, store: JSONStore.temporary())
            .handle(request: JSONRPCRequest(id: 1, method: "list-sessions-live"))
        let entry = resp.result?["sessions"]?.objectValue?[manager.id.uuidString]?.objectValue
        #expect(entry != nil)
        #expect(entry?["analytics"] == nil)
    }
}
