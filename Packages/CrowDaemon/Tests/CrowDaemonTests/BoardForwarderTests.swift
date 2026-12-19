import Foundation
import Testing
import CrowCore
import CrowClaude
import CrowCodex
import CrowEngine
import CrowProvider
import CrowGit
import CrowIPC
import CrowPersistence
@testable import CrowDaemon

/// Board RPCs (Ticket Board / Reviews) answer locally off the
/// daemon's own `AppState`. This suite pins the no-provider contract — no
/// tmux/providers needed — so the web UI degrades gracefully: reads return an
/// empty board, actions surface an application error.
@Suite struct BoardForwarderTests {
    /// A router with no providers / tmux wired.
    @MainActor
    private func offlineRouter() -> CommandRouter {
        makeCommandRouter(
            appState: AppState(),
            store: JSONStore.temporary(),
            git: GitManager(),
            devRoot: NSTemporaryDirectory(),
            cockpit: nil)
    }

    @Test @MainActor func readBoardsReturnEmptyWhenAppDown() async {
        let router = offlineRouter()

        let tickets = await router.handle(request: JSONRPCRequest(id: 1, method: "list-tickets"))
        #expect(tickets.error == nil)
        #expect(tickets.result?["issues"]?.arrayValue?.isEmpty == true)
        #expect(tickets.result?["done_last_24h"]?.intValue == 0)

        let reviews = await router.handle(request: JSONRPCRequest(id: 2, method: "list-reviews"))
        #expect(reviews.error == nil)
        #expect(reviews.result?["reviews"]?.arrayValue?.isEmpty == true)

        let live = await router.handle(request: JSONRPCRequest(id: 4, method: "list-sessions-live"))
        #expect(live.error == nil)
        #expect(live.result?["sessions"]?.objectValue?.isEmpty == true)
    }

    @Test @MainActor func boardActionsErrorWhenAppDown() async {
        let router = offlineRouter()
        // Spawn/label actions genuinely need the app's SessionService / gh; they
        // still error with the app down. (The store-backed status transitions —
        // mark-in-review / complete-session / set-session-active — now run
        // locally, so they're covered by LocalStatusTests instead.)
        let actions = [
            "work-on-issue", "batch-work-on-issues", "start-review", "batch-start-review",
            "refresh-tickets",
            "create-manager", "mark-issue-done", "add-merge-label", "retry-auto-merge",
        ]
        for method in actions {
            let resp = await router.handle(request: JSONRPCRequest(id: 1, method: method))
            #expect(resp.error != nil, "\(method) should error when the app is down")
            #expect(resp.error?.code == RPCErrorCode.applicationError, "\(method) should be an application error")
        }
    }
}

/// #752: the web board's batch "Start Working (N)" dispatches a single
/// `batch-work-on-issues` RPC, which types one `/crow-batch-workspace url1 url2 …`
/// line into the Manager. These pin the URL contract — the URLs reach the agent
/// as keystrokes, so anything that isn't a plain http(s) URL must be dropped.
@Suite struct BatchWorkOnIssuesTests {
    @Test func acceptsPlainHTTPURLsOnly() {
        #expect(isSafeIssueURL("https://github.com/acme/api/issues/7"))
        #expect(isSafeIssueURL("http://gitlab.example.com/org/repo/-/issues/42"))

        #expect(!isSafeIssueURL(""))
        #expect(!isSafeIssueURL("javascript:alert(1)"))
        #expect(!isSafeIssueURL("ftp://example.com/x"))
        #expect(!isSafeIssueURL("https://example.com/a b"))            // whitespace
        #expect(!isSafeIssueURL("https://example.com/x\n/crow-workspace evil"))  // newline injection
        #expect(!isSafeIssueURL("https://example.com/x\u{7F}"))        // DEL
    }

    @Test func workspaceLaunchCommandWorkVsExplore() {
        #expect(workspaceLaunchCommand(urls: ["https://github.com/o/r/issues/1"], explore: false)
            == "/crow-workspace https://github.com/o/r/issues/1\n")
        #expect(workspaceLaunchCommand(urls: ["https://github.com/o/r/issues/1"], explore: true)
            == "/crow-workspace --explore https://github.com/o/r/issues/1\n")
        #expect(workspaceLaunchCommand(
            urls: ["https://github.com/o/r/issues/1", "https://github.com/o/r/issues/2"],
            explore: false)
            == "/crow-batch-workspace https://github.com/o/r/issues/1 https://github.com/o/r/issues/2\n")
        #expect(workspaceLaunchCommand(
            urls: ["https://github.com/o/r/issues/1", "https://github.com/o/r/issues/2"],
            explore: true)
            == "/crow-batch-workspace --explore https://github.com/o/r/issues/1 https://github.com/o/r/issues/2\n")
    }

    /// The `crow:auto` / `crow:explore` watcher starts sessions no one is
    /// watching, so its command is always `--unattended` (#1608); the board's
    /// own buttons are not.
    @Test func autoDispatchLaunchCommandIsUnattended() {
        #expect(autoDispatchLaunchCommand(urls: ["https://github.com/o/r/issues/1"], explore: false)
            == "/crow-workspace --unattended https://github.com/o/r/issues/1\n")
        #expect(autoDispatchLaunchCommand(urls: ["https://github.com/o/r/issues/1"], explore: true)
            == "/crow-workspace --explore --unattended https://github.com/o/r/issues/1\n")
        #expect(autoDispatchLaunchCommand(
            urls: ["https://github.com/o/r/issues/1", "https://github.com/o/r/issues/2"],
            explore: false)
            == "/crow-batch-workspace --unattended https://github.com/o/r/issues/1 https://github.com/o/r/issues/2\n")
        #expect(workspaceLaunchCommand(urls: ["https://github.com/o/r/issues/1"], explore: false)
            == "/crow-workspace https://github.com/o/r/issues/1\n")
    }

    /// Params validation is reached only once tmux is available; with the app
    /// down the applicationError guard fires first (same ordering as
    /// `work-on-issue`), which `boardActionsErrorWhenAppDown` already pins.
    @Test @MainActor func missingURLsErrorsWhenTmuxUnavailable() async {
        let router = makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)
        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "batch-work-on-issues", params: ["urls": .array([])]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
    }

    /// CROW-865: `batch-start-review` takes the same `urls` array. It shares
    /// `isSafeIssueURL` and the same guard ordering, so with the app down the
    /// applicationError fires before params validation here too.
    @Test @MainActor func batchStartReviewSharesTheURLsContract() async {
        let router = makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)
        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "batch-start-review", params: ["urls": .array([])]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)

        #expect(isSafeIssueURL("https://github.com/corveil/crow/pull/865"))
        #expect(!isSafeIssueURL("javascript:alert(1)"))
    }
}

/// Records which sessions `SessionService` asked analytics for — the observable
/// edge of `writeAnalyticsSnapshot`.
private actor SnapshotProbe {
    private var seen: Set<UUID> = []
    func record(_ id: UUID) { seen.insert(id) }
    func sawSnapshot(for id: UUID) -> Bool { seen.contains(id) }
}

/// Every subprocess "succeeds" with empty output, so a provider backend's
/// `gh`/`glab` call completes without touching the network. Lets the
/// `markIssueDone` success path run in a unit test.
private struct StubShellRunner: ShellRunner {
    func run(args: [String], env: [String: String], cwd: String?) async throws -> String { "" }
}

/// M-E slice: the store-backed session status transitions run locally off the
/// daemon's own state, so they work headless. With no `SessionService` (the
/// no-tmux host) `applySessionStatus` falls back to writing `appState` + `store`
/// directly (CROW-581).
///
/// #816 added the CLI verbs on top of these, plus the preconditions the web UI
/// enforces by hiding menu items — a `crow` caller has no such affordance, so
/// the guards have to live server-side.
///
/// #876 moved `mark-in-review` into the provider-side group: it now transitions
/// the board *before* writing the session status, so its guards come from
/// `IssueTracker` as `SessionActionError` and it needs a tracker to run at all.
/// The other two verbs remain pure local writes.
@Suite struct LocalStatusTests {
    /// `ticketURL` is nil unless asked for: `mark-in-review` requires one, the
    /// other two transitions don't.
    ///
    /// The tracker runs over a `StubShellRunner`, so `mark-in-review`'s provider
    /// call completes against empty `gh` output — no board, no network — rather
    /// than being skipped. `provider` is set for the same reason: without it the
    /// tracker throws `.noProvider` before reaching the transition.
    @MainActor
    private func seededRouter(ticketURL: String? = nil, isManager: Bool = false)
        -> (CommandRouter, AppState, Session) {
        let appState = AppState()
        let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crowd-status-\(UUID().uuidString)"))
        var session = Session(
            name: isManager ? "Manager" : "s",
            kind: isManager ? .manager : .work,
            agentKind: .claudeCode)
        session.ticketURL = ticketURL
        session.provider = .github
        appState.sessions = [session]
        store.mutate { $0.sessions = [session] }
        let tracker = IssueTracker(
            appState: appState,
            providerManager: ProviderManager(shellRunner: StubShellRunner()),
            store: store)
        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil, tracker: tracker)
        return (router, appState, session)
    }

    @Test @MainActor func statusTransitionsRunLocallyWhenAppDown() async {
        for (method, expected) in [
            ("mark-in-review", SessionStatus.inReview),
            ("complete-session", .completed),
            ("set-session-active", .active),
        ] {
            // Seed a ticket unconditionally — harmless for the two verbs that
            // don't require one, and satisfies mark-in-review's guard.
            let (router, appState, session) = seededRouter(
                ticketURL: "https://github.com/corveil/crow/issues/816")
            let resp = await router.handle(request: JSONRPCRequest(
                id: 1, method: method, params: ["session_id": .string(session.id.uuidString)]))
            #expect(resp.error == nil, "\(method) should run locally with the app down")
            #expect(resp.result?["status"]?.stringValue == expected.rawValue)
            #expect(resp.result?["session_id"]?.stringValue == session.id.uuidString)
            #expect(appState.sessions.first?.status == expected)
        }
    }

    @Test @MainActor func statusTransitionRejectsMissingSessionID() async {
        let (router, _, _) = seededRouter()
        for method in ["mark-in-review", "complete-session", "set-session-active"] {
            let resp = await router.handle(request: JSONRPCRequest(id: 1, method: method))
            #expect(resp.error?.code == RPCErrorCode.invalidParams, "\(method) with no session_id")
        }
    }

    /// The tracker guard precedes param validation, matching `mark-issue-done`
    /// (`LocalLiveActionTests` pins the same ordering there): a daemon with no
    /// provider reports the missing capability rather than degrading to the
    /// status-only write #876 removed.
    @Test @MainActor func markInReviewRequiresATracker() async {
        let appState = AppState()
        let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crowd-status-\(UUID().uuidString)"))
        var session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        session.ticketURL = "https://github.com/corveil/crow/issues/876"
        session.provider = .github
        appState.sessions = [session]
        store.mutate { $0.sessions = [session] }
        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)

        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "mark-in-review", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
        #expect(appState.sessions.first?.status != .inReview, "status must not move without a board move")
    }

    @Test @MainActor func statusTransitionRejectsUnknownSession() async {
        let (router, _, _) = seededRouter()
        for method in ["mark-in-review", "complete-session", "set-session-active"] {
            let resp = await router.handle(request: JSONRPCRequest(
                id: 1, method: method, params: ["session_id": .string(UUID().uuidString)]))
            #expect(resp.error?.code == RPCErrorCode.applicationError, "\(method) on an unknown session")
        }
    }

    /// `SessionService.updateSessionStatus` silently skips managers. Surfacing
    /// that as an error is the whole point — a CLI caller must not get a success
    /// receipt for a write that never happened.
    @Test @MainActor func statusTransitionsRejectManagerSessions() async {
        for method in ["mark-in-review", "complete-session", "set-session-active"] {
            let (router, appState, session) = seededRouter(
                ticketURL: "https://github.com/corveil/crow/issues/816", isManager: true)
            let resp = await router.handle(request: JSONRPCRequest(
                id: 1, method: method, params: ["session_id": .string(session.id.uuidString)]))
            #expect(resp.error?.code == RPCErrorCode.applicationError, "\(method) on a manager")
            #expect(appState.sessions.first?.status != .completed)
        }
    }

    /// Mirrors the web UI gating `s.ticket_url` before offering "Mark In Review".
    @Test @MainActor func markInReviewRequiresLinkedTicket() async {
        let (router, appState, session) = seededRouter(ticketURL: nil)
        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "mark-in-review", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
        #expect(appState.sessions.first?.status != .inReview, "status must not move on a rejected call")
    }

    /// The branch a production daemon actually takes. `seededRouter` passes no
    /// `SessionService`, so the tests above only cover the no-tmux fallback
    /// write — this one pins that with a `SessionService` present the status
    /// still lands, and that `.completed` reaches `writeAnalyticsSnapshot`
    /// (the snapshot that the pre-#816 direct write silently skipped).
    @Test @MainActor func completeSessionRoutesThroughSessionServiceAndSnapshots() async {
        let appState = AppState()
        let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crowd-status-svc-\(UUID().uuidString)"))
        let session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        appState.sessions = [session]
        store.mutate { $0.sessions = [session] }

        // `writeAnalyticsSnapshot` consults `analyticsProvider` first; observing
        // that call is how we prove the SessionService path ran.
        let probe = SnapshotProbe()
        let service = SessionService(
            store: store, appState: appState,
            analyticsProvider: { id in await probe.record(id); return nil })

        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil, sessionService: service)

        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "complete-session", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error == nil)
        #expect(resp.result?["status"]?.stringValue == "completed")
        #expect(appState.sessions.first?.status == .completed)
        #expect(store.data.sessions.first?.status == .completed, "the store write must go through too")

        // The snapshot is scheduled on a detached Task; give it a moment to land.
        for _ in 0..<50 where await !probe.sawSnapshot(for: session.id) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(await probe.sawSnapshot(for: session.id),
                "completing via SessionService must schedule the analytics snapshot")
    }

    /// Managers are rejected before `SessionService` is consulted, so the
    /// analytics path is never entered for them.
    @Test @MainActor func managerRejectionHoldsWithSessionServicePresent() async {
        let appState = AppState()
        let store = JSONStore.temporary()
        let session = Session(name: "Manager", kind: .manager, agentKind: .claudeCode)
        appState.sessions = [session]
        let service = SessionService(store: store, appState: appState)

        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil, sessionService: service)

        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "complete-session", params: ["session_id": .string(session.id.uuidString)]))
        #expect(resp.error?.code == RPCErrorCode.applicationError)
        #expect(appState.sessions.first?.status != .completed)
    }

    /// `IssueTracker.markIssueDone` completes the session through
    /// `appState.onCompleteSession`, which the daemon only wires inside
    /// `wireTerminalAutomations` — i.e. only when a `SessionService` exists. On
    /// a no-tmux host that callback is nil, so closing the provider issue used
    /// to leave the Crow session active while `mark-issue-done` still returned
    /// `{"ok":true}` — the same false-success this PR exists to kill, and it
    /// contradicted the documented "on success the session flips to completed".
    ///
    /// The handler now applies `.completed` itself, so this holds with no
    /// `SessionService` at all.
    @Test @MainActor func markIssueDoneCompletesSessionWithoutSessionService() async {
        let appState = AppState()
        let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crowd-mid-\(UUID().uuidString)"))
        var session = Session(name: "s", kind: .work, agentKind: .claudeCode)
        session.ticketURL = "https://github.com/corveil/crow/issues/816"
        session.provider = .github
        appState.sessions = [session]
        store.mutate { $0.sessions = [session] }

        // Stubbed shell → `gh issue close` "succeeds", so markIssueDone runs to
        // completion and reaches the nil `onCompleteSession`.
        let tracker = IssueTracker(
            appState: appState,
            providerManager: ProviderManager(shellRunner: StubShellRunner()),
            store: .temporary())

        let router = makeCommandRouter(
            appState: appState, store: store, git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil,
            tracker: tracker, sessionService: nil)   // ← the no-tmux shape

        let resp = await router.handle(request: JSONRPCRequest(
            id: 1, method: "mark-issue-done", params: ["session_id": .string(session.id.uuidString)]))

        #expect(resp.error == nil)
        #expect(resp.result?["ok"]?.boolValue == true)
        #expect(appState.sessions.first?.status == .completed,
                "a closed issue must leave the session completed even with no SessionService")
        #expect(store.data.sessions.first?.status == .completed, "and it must be persisted")
    }

    /// Completing an already-completed session must stay legal: the UI's
    /// active/inReview gating is a menu affordance, not a rule, and scripts
    /// need `crow complete-session` to be idempotent.
    @Test @MainActor func completeSessionIsIdempotent() async {
        let (router, appState, session) = seededRouter()
        for _ in 0..<2 {
            let resp = await router.handle(request: JSONRPCRequest(
                id: 1, method: "complete-session", params: ["session_id": .string(session.id.uuidString)]))
            #expect(resp.error == nil, "repeat complete-session must not fail")
        }
        #expect(appState.sessions.first?.status == .completed)
    }
}

/// Unlike the board reads, `list-agents` is **local**: the daemon registers its
/// own coding agents at startup, so the agent picker works with the desktop app
/// down (CROW-581, M-B). This pins that inversion — a bare router still
/// returns the registered agents.
@Suite struct AgentsLocalTests {
    @Test @MainActor func listAgentsIsLocalNotForwarded() async {
        // Register in this process's registry, as `CrowDaemon.run()` does.
        AgentRegistry.shared.register(ClaudeCodeAgent())

        let router = makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil)

        let resp = await router.handle(request: JSONRPCRequest(id: 1, method: "list-agents"))
        #expect(resp.error == nil)
        let agents = resp.result?["agents"]?.arrayValue ?? []
        let kinds = agents.compactMap { $0.objectValue?["kind"]?.stringValue }
        #expect(kinds.contains(AgentKind.claudeCode.rawValue),
                "list-agents must serve the locally-registered Claude agent even with the app down")

        // #879: every agent object now carries an `available` flag + `binary`
        // token so the pickers can grey out off-PATH agents with a tooltip. The
        // registered Claude agent is available.
        let claude = agents.first { $0.objectValue?["kind"]?.stringValue == AgentKind.claudeCode.rawValue }
        #expect(claude?.objectValue?["available"]?.boolValue == true,
                "list-agents must report the availability flag (#879)")
        #expect(claude?.objectValue?["binary"]?.stringValue == "claude",
                "list-agents must report the PATH binary token for the disabled-picker tooltip (#879)")
    }

    // #879: the actual point of the PR — an **unavailable** agent must still
    // appear in the listing, flagged `available: false` (so the pickers can grey
    // it out) and **not** the default, while an available one flags
    // `available: true`. Exercises `agentListings()` — the exact projection both
    // `list-agents` handlers serialize — against a **fresh** registry, so there's
    // no shared-singleton mutation to leak into sibling tests.
    @Test func listingReportsUnavailableAgents() {
        let reg = AgentRegistry()
        reg.register(ClaudeCodeAgent())                            // available
        reg.registerKnown(OpenAICodexAgent(), available: false)    // off-PATH

        let listings = reg.agentListings()

        let claude = listings.first { $0.kind == .claudeCode }
        #expect(claude?.available == true)
        #expect(claude?.isDefault == true, "the available first-registered agent is the default")
        #expect(claude?.binary == "claude")

        let codex = listings.first { $0.kind == .codex }
        #expect(codex != nil, "an off-PATH agent must be listed, not hidden (#879)")
        #expect(codex?.available == false, "an off-PATH agent must be flagged available:false")
        #expect(codex?.binary == "codex", "the tooltip needs the PATH binary token")
        #expect(codex?.isDefault == false, "an unavailable agent must never be the default")

        // …and it stays unlaunchable: unavailable ⇒ out of the launchable map.
        #expect(reg.agent(for: .codex) == nil)
        #expect(reg.registeredKind(.codex) == nil)
    }

    // #879: `registerKnown(_:available:)` surfaces an off-PATH agent for the
    // pickers **without** making it launchable — the launch gate
    // (`agent(for:)` / `registeredKind` / `defaultAgent`) stays keyed on the
    // available map, so a greyed-out picker row can never actually launch. Uses
    // a fresh registry so the process-wide singleton other tests populate can't
    // leak in.
    @Test @MainActor func unavailableAgentSurfacesButStaysUnlaunchable() {
        let reg = AgentRegistry()
        reg.registerKnown(ClaudeCodeAgent(), available: false)

        // Unavailable ⇒ not launchable, not gate-passable, not a default.
        #expect(reg.agent(for: .claudeCode) == nil)
        #expect(reg.registeredKind(.claudeCode) == nil)
        #expect(reg.defaultAgent == nil)

        // …but still listed for the pickers, flagged unavailable.
        let known = reg.allKnownAgents()
        #expect(known.count == 1)
        #expect(known.first?.agent.kind == .claudeCode)
        #expect(known.first?.available == false)
    }

    // The available path: registering a resolved agent makes it launchable and
    // (being first) the default, and lists it as available.
    @Test @MainActor func availableAgentIsLaunchableAndDefault() {
        let reg = AgentRegistry()
        reg.registerKnown(ClaudeCodeAgent(), available: true)

        #expect(reg.agent(for: .claudeCode) != nil)
        #expect(reg.registeredKind(.claudeCode) == .claudeCode)
        #expect(reg.defaultAgent?.kind == .claudeCode)
        #expect(reg.allKnownAgents().first?.available == true)
    }
}

/// M-C inversion: when the daemon owns the board services, `list-tickets` /
/// `list-reviews` answer **locally** off `appState` (populated by the daemon's
/// own IssueTracker) instead of forwarding — so the boards work with the app
/// down (CROW-581). The service instances here are never polled; passing them
/// just flips the router to the owned-data path.
@Suite struct LocalBoardTests {
    @Test @MainActor func listTicketsServesLocalAppStateWhenOwned() async {
        let appState = AppState()
        appState.assignedIssues = [
            AssignedIssue(
                id: "github:acme/api#7", number: 7, title: "Fix login", state: "open",
                url: "https://github.com/acme/api/issues/7", repo: "acme/api",
                provider: .github, projectStatus: .backlog),
        ]
        let tracker = IssueTracker(appState: appState, providerManager: ProviderManager(), store: .temporary())
        let router = makeCommandRouter(
            appState: appState, store: JSONStore.temporary(), git: GitManager(),
            devRoot: NSTemporaryDirectory(), cockpit: nil, tracker: tracker)

        let resp = await router.handle(request: JSONRPCRequest(id: 1, method: "list-tickets"))
        #expect(resp.error == nil)
        let issues = resp.result?["issues"]?.arrayValue ?? []
        #expect(issues.count == 1)
        #expect(issues.first?.objectValue?["number"]?.intValue == 7)
    }
}

/// `get-config` / `set-config` back the web Settings modal. Unlike the board
/// reads (which return empty when the app is down), config falls back to reading
/// and writing `{devRoot}/.claude/config.json` directly, so Settings work
/// headless. This suite pins that app-down contract: credential **values** are
/// stripped on read and preserved (never clobbered) on write.
@Suite struct ConfigForwarderTests {
    /// A fresh, isolated devRoot so each test owns its `.claude/config.json`.
    private func tempDevRoot() -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crowd-config-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func offlineRouter(devRoot: String) -> CommandRouter {
        makeCommandRouter(
            appState: AppState(), store: JSONStore.temporary(), git: GitManager(),
            devRoot: devRoot, cockpit: nil)
    }

    /// A config carrying plaintext secrets, so we can prove they never leave and
    /// are never clobbered.
    private func configWithSecrets() -> AppConfig {
        var c = AppConfig()
        c.remoteControlEnabled = true
        c.jiraCredential = JiraCredential(username: "me@corp.com", tokenRef: "PLAINTEXT-JIRA-TOKEN")
        c.managerGateway = WorkspaceGateway(
            baseURL: "https://gw.example", customHeaders: ["Authorization": "Bearer GATEWAY-SECRET"])
        return c
    }

    private func encode(_ config: AppConfig) throws -> String {
        String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
    }

    @Test @MainActor func getConfigStripsSecretsWhenAppDown() async throws {
        let devRoot = tempDevRoot()
        try ConfigStore.saveConfig(configWithSecrets(), devRoot: devRoot)

        let resp = await offlineRouter(devRoot: devRoot)
            .handle(request: JSONRPCRequest(id: 1, method: "get-config"))
        #expect(resp.error == nil)
        #expect(resp.result?["app_running"]?.boolValue == false)
        #expect(resp.result?["dev_root"]?.stringValue == devRoot)
        // First-run gate fields (CROW-605). `configured` reflects the App Support
        // pointer (machine-global), not the per-test cwd-fallback `dev_root`.
        #expect(resp.result?["configured"]?.boolValue != nil)
        let defaultRoot = try #require(resp.result?["default_dev_root"]?.stringValue)
        #expect(defaultRoot.hasSuffix("/Dev"))

        let json = try #require(resp.result?["config"]?.stringValue)
        // Plaintext secrets must not appear anywhere in the transported string.
        #expect(!json.contains("PLAINTEXT-JIRA-TOKEN"))
        #expect(!json.contains("GATEWAY-SECRET"))

        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(decoded.jiraCredential?.username == "me@corp.com")   // non-secret kept
        #expect(decoded.jiraCredential?.tokenRef == "")              // secret stripped
        #expect(decoded.managerGateway?.baseURL == "https://gw.example")
        #expect(decoded.managerGateway?.customHeaders["Authorization"] == "")
        #expect(decoded.remoteControlEnabled == true)
    }

    /// CROW-1478: `get-config` names the org each stored gateway was derived
    /// from, so the Settings picker can show it on every open — and nothing
    /// else about the key. A manual gateway, an unset one, and a gateway
    /// whose key the connection doesn't hold have no entry.
    @Test @MainActor func getConfigReportsGatewayOrgsWithoutKeys() async throws {
        let devRoot = tempDevRoot()
        let connection = CorveilConnection(
            baseURL: "https://corveil.example", clientID: "crow-client",
            orgKeys: [
                CorveilOrgKey(orgID: "org_radius", orgName: "RadiusMethod",
                              keyID: "key-radius-id", keyPrefix: "sk-citadel-RAD"),
                CorveilOrgKey(orgID: "org_acme", orgName: "Acme",
                              keyID: "key-acme-id", keyPrefix: "sk-citadel-ACM"),
            ],
            orgKeySecrets: ["org_radius": "sk-citadel-RADIUS-SECRET", "org_acme": "sk-citadel-ACME-SECRET"])
        var c = AppConfig()
        c.corveilConnection = connection
        c.managerGateway = connection.derivedGateway(orgID: "org_radius")
        let derived = WorkspaceInfo(name: "Corveil", gateway: connection.derivedGateway(orgID: "org_acme"))
        let manual = WorkspaceInfo(name: "Manual", gateway: WorkspaceGateway(
            baseURL: "https://corveil.example", customHeaders: ["x-citadel-api-key": "sk-citadel-HAND-ENTERED"]))
        let off = WorkspaceInfo(name: "Personal")
        c.workspaces = [derived, manual, off]
        try ConfigStore.saveConfig(c, devRoot: devRoot)

        let resp = await offlineRouter(devRoot: devRoot)
            .handle(request: JSONRPCRequest(id: 1, method: "get-config"))
        #expect(resp.error == nil)
        let orgs = try #require(resp.result?["gateway_orgs"]?.objectValue)
        let manager = try #require(orgs["manager"]?.objectValue)
        #expect(manager["org_id"]?.stringValue == "org_radius")
        #expect(manager["org_name"]?.stringValue == "RadiusMethod")
        let workspaces = try #require(orgs["workspaces"]?.objectValue)
        #expect(workspaces.count == 1)
        let entry = try #require(workspaces[derived.id.uuidString]?.objectValue)
        #expect(entry["org_id"]?.stringValue == "org_acme")
        #expect(entry["org_name"]?.stringValue == "Acme")
        #expect(Set(entry.keys) == ["org_id", "org_name"])
        #expect(workspaces[manual.id.uuidString] == nil)
        #expect(workspaces[off.id.uuidString] == nil)

        // No key secret anywhere in the response, including the stripped config,
        // and no key metadata at all in the new field.
        let whole = String(decoding: try JSONEncoder().encode(resp.result), as: UTF8.self)
        let field = String(decoding: try JSONEncoder().encode(JSONValue.object(orgs)), as: UTF8.self)
        for secret in ["RADIUS-SECRET", "ACME-SECRET", "HAND-ENTERED"] {
            #expect(!whole.contains(secret), "\(secret)")
        }
        for metadata in ["key-radius-id", "key-acme-id", "sk-citadel"] {
            #expect(!field.contains(metadata), "\(metadata)")
        }
    }

    /// No connection, no gateways: the field is still there, and empty.
    @Test @MainActor func getConfigGatewayOrgsEmptyWithoutConnection() async throws {
        let resp = await offlineRouter(devRoot: tempDevRoot())
            .handle(request: JSONRPCRequest(id: 1, method: "get-config"))
        let orgs = try #require(resp.result?["gateway_orgs"]?.objectValue)
        #expect(orgs["manager"] == nil)
        #expect(orgs["workspaces"]?.objectValue?.isEmpty == true)
    }

    @Test @MainActor func getConfigReturnsDefaultWhenNoFile() async throws {
        let resp = await offlineRouter(devRoot: tempDevRoot())
            .handle(request: JSONRPCRequest(id: 1, method: "get-config"))
        #expect(resp.error == nil)
        let json = try #require(resp.result?["config"]?.stringValue)
        // Decodes to a valid (default) config — no crash, no error.
        _ = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
    }

    @Test @MainActor func setConfigPreservesStoredSecretsWhenAppDown() async throws {
        let devRoot = tempDevRoot()
        try ConfigStore.saveConfig(configWithSecrets(), devRoot: devRoot)

        // Simulate a browser: it got the stripped config, flipped a non-secret
        // toggle, and sent it back with the credential values still blank.
        var incoming = SettingsSecrets.strippedForTransport(configWithSecrets())
        incoming.remoteControlEnabled = false

        let resp = await offlineRouter(devRoot: devRoot).handle(request: JSONRPCRequest(
            id: 1, method: "set-config", params: ["config": .string(try encode(incoming))]))
        #expect(resp.error == nil)
        #expect(resp.result?["saved"]?.boolValue == true)

        // On disk: the stored secrets survived; the non-secret edit applied.
        let saved = try #require(ConfigStore.loadConfig(devRoot: devRoot))
        #expect(saved.jiraCredential?.tokenRef == "PLAINTEXT-JIRA-TOKEN")
        #expect(saved.managerGateway?.customHeaders["Authorization"] == "Bearer GATEWAY-SECRET")
        #expect(saved.remoteControlEnabled == false)
    }

    @Test @MainActor func setConfigRejectsMalformedConfig() async {
        let resp = await offlineRouter(devRoot: tempDevRoot()).handle(request: JSONRPCRequest(
            id: 1, method: "set-config", params: ["config": .string("not-json")]))
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }

    @Test @MainActor func runSetupRejectsWhenAlreadyConfigured() async throws {
        // Under a test process ConfigStore reads a per-process temp pointer, never
        // the developer's real one (ADR 0012, #1646), so this only covers the
        // "already configured" rejection when a test has saved a pointer. When
        // none exists, skip.
        guard ConfigStore.loadDevRoot() != nil else { return }
        let resp = await offlineRouter(devRoot: tempDevRoot()).handle(request: JSONRPCRequest(
            id: 1, method: "run-setup",
            params: [
                "dev_root": .string("/tmp/crow-605-should-not-create"),
                "config": .string(try encode(AppConfig())),
            ]))
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }

    @Test @MainActor func runSetupRejectsMissingDevRoot() async {
        // Only meaningful when no pointer exists (otherwise the already-configured
        // guard fires first). Either way we expect invalidParams.
        let resp = await offlineRouter(devRoot: tempDevRoot()).handle(request: JSONRPCRequest(
            id: 1, method: "run-setup",
            params: ["config": .string("{}")]))
        #expect(resp.error?.code == RPCErrorCode.invalidParams)
    }
}


/// CROW-1609: the epic fields each `list-tickets` row carries.
@Suite struct TicketEpicFieldsTests {
    @Test func subTicketNamesItsEpicAndItsProgress() {
        let issue = AssignedIssue(
            id: "github:corveil/crow#1601", number: 1601, title: "Sub", state: "open",
            url: "https://github.com/corveil/crow/issues/1601", repo: "corveil/crow", provider: .github,
            parentKey: "corveil/crow#1600", parentSummary: "Epics on the board",
            parentURL: "https://github.com/corveil/crow/issues/1600", parentState: "open",
            parentProgress: SubIssueProgress(completed: 3, total: 7))
        let fields = ticketEpicFields(issue)
        #expect(fields["parent_key"] == .string("corveil/crow#1600"))
        #expect(fields["parent_summary"] == .string("Epics on the board"))
        #expect(fields["parent_url"] == .string("https://github.com/corveil/crow/issues/1600"))
        #expect(fields["parent_state"] == .string("open"))
        #expect(fields["parent_progress"] == .object(["done": .int(3), "total": .int(7)]))
        #expect(fields["sub_issues"] == .null)
        #expect(fields["is_epic"] == .bool(false))
    }

    @Test func subTicketOfAClosedEpicSaysSo() {
        // CROW-1721: the board hides a closed epic on the working tabs by it.
        let issue = AssignedIssue(
            id: "github:corveil/corveil#5617", number: 5617, title: "Sub", state: "open",
            url: "https://github.com/corveil/corveil/issues/5617", repo: "corveil/corveil", provider: .github,
            parentKey: "corveil/corveil#5616", parentURL: "https://github.com/corveil/corveil/issues/5616",
            parentState: "closed")
        #expect(ticketEpicFields(issue)["parent_state"] == .string("closed"))
    }

    @Test func epicCarriesItsOwnSubIssues() {
        let issue = AssignedIssue(
            id: "github:corveil/crow#1600", number: 1600, title: "Epic", state: "open",
            url: "https://github.com/corveil/crow/issues/1600", repo: "corveil/crow",
            labels: [LabelInfo(name: "epic")], provider: .github,
            subIssueProgress: SubIssueProgress(completed: 1, total: 4))
        let fields = ticketEpicFields(issue)
        #expect(fields["sub_issues"] == .object(["done": .int(1), "total": .int(4)]))
        #expect(fields["is_epic"] == .bool(true))
        #expect(fields["parent_key"] == .null)
    }

    @Test func ticketWithoutAnEpicHasEveryKeyAsNull() {
        let issue = AssignedIssue(
            id: "github:o/r#1", number: 1, title: "T", state: "open", url: "u", repo: "o/r", provider: .github)
        let fields = ticketEpicFields(issue)
        // Every key is present, so a client can tell "no epic" from an old daemon.
        #expect(Set(fields.keys) == [
            "parent_key", "parent_summary", "parent_url", "parent_state", "parent_progress", "sub_issues", "is_epic",
        ])
        for key in ["parent_key", "parent_summary", "parent_url", "parent_state", "parent_progress", "sub_issues"] {
            #expect(fields[key] == .null, "\(key)")
        }
    }
}
