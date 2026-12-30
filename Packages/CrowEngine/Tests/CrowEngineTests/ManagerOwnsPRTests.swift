import CrowCore
import CrowIPC
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// crow#2089: a Manager with a PR linked is that PR's session for its status,
/// its merge setting and its merge.
///
/// - It starts as Ask me, whatever the workspace says, and its setting counts
///   for the PR it was chosen for only.
/// - It merges through the gate a work session's PR merges through.
/// - A poll shows its PR and types nothing into it.
/// - A merged PR leaves it open.
///
/// A Manager with no PR linked has none of it.
@Suite("A Manager that owns a PR (crow#2089)")
@MainActor
struct ManagerOwnsPRTests {
    typealias Base = SessionAutonomyEngineTests
    typealias GitHub = SessionAutonomyEngineTests.ScriptedGitHub

    static let otherPRURL = "https://github.com/acme/tools/pull/43"

    /// A Manager with PR #42 linked, whose commits are its own.
    func manager(
        _ setting: SessionAutonomy? = nil, workspaces: [WorkspaceInfo] = [],
        shell: GitHub = GitHub(latestReviewStates: ["APPROVED"])
    ) async throws -> Base.Harness {
        let h = Base.harness(kind: .manager, workspaces: workspaces, shell: shell)
        shell.crowSession = h.session.id
        if let setting { _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: setting) }
        return h
    }

    func current(_ h: Base.Harness) -> Session { h.state.sessions.first { $0.id == h.session.id }! }
    func mode(_ h: Base.Harness) -> SessionAutonomy? { h.tracker.autonomy(for: current(h))?.mode }
    func merges(_ h: Base.Harness) -> [[String]] { h.shell.calls.filter { $0.starts(with: ["gh", "pr", "merge"]) } }

    func link(_ h: Base.Harness, _ url: String?) {
        h.state.links[h.session.id] = url.map {
            [SessionLink(sessionID: h.session.id, label: "PR", url: $0, linkType: .pr)]
        } ?? []
    }

    static let approved = Base.pr(reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"])

    // MARK: - The setting

    /// A work session with the same workspace starts as Ship.
    @Test(arguments: [
        WorkspaceInfo(name: "Acme", fullSendRepos: ["acme/tools"]),
        WorkspaceInfo(name: "Acme", defaultMergeSetting: .ship),
    ])
    func startsAsAskMeWhateverTheWorkspaceSays(workspace: WorkspaceInfo) async throws {
        for kind in [SessionKind.work, .manager] {
            let h = Base.harness(kind: kind, workspaces: [workspace], shell: GitHub(latestReviewStates: ["APPROVED"]))
            h.shell.crowSession = h.session.id
            h.state.worktrees[h.session.id] = [SessionWorktree(
                sessionID: h.session.id, repoName: "tools", repoPath: "/dev/Acme/tools",
                worktreePath: "/dev/Acme/tools-1", branch: "feature/x")]
            #expect(mode(h) == (kind == .work ? .ship : .ask), "\(kind)")
            // And once a poll has stored it.
            h.tracker.applyPRStatuses(viewerPRs: [Base.pr(labeled: false, reviewDecision: "APPROVED")])
            try await Base.drain(h)
            #expect(h.setting?.mode == (kind == .work ? .ship : .ask), "\(kind)")
            if kind == .manager {
                #expect(h.setting?.source == .default)
                #expect(h.shell.writes.isEmpty, "no label, no merge")
            }
        }
    }

    @Test func aPersonsLabelMakesItShip() async throws {
        let h = try await manager()
        h.tracker.applyPRStatuses(viewerPRs: [Base.pr()])
        #expect(mode(h) == .ship)
        #expect(h.setting?.source == .label)
        try await Base.drain(h)
    }

    @Test func setAutonomyWorksWithAPRAndNotFromInsideWhenItLoosens() async throws {
        let h = try await manager()
        for to in [SessionAutonomy.ship, .hold, .ask, .ship] {
            _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: to)
            #expect(mode(h) == to)
            #expect(h.stored?.mode == to, "a restart keeps it")
            #expect(h.shell.labels == (to == .ship ? ["crow:merge"] : []))
        }
        // The Manager's own agent may tighten it only.
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .hold, caller: h.session.id)
        for to: SessionAutonomy? in [.ship, .ask, nil] {
            await #expect(throws: SessionActionError.self) {
                _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: to, caller: h.session.id)
            }
        }
        await #expect(throws: SessionActionError.self) {
            _ = try await h.tracker.addMergeLabel(sessionID: h.session.id, caller: h.session.id)
        }
        #expect(mode(h) == .hold)
    }

    @Test func everyVerbOnItsPRSaysWhenNoneIsLinked() async throws {
        let h = try await manager()
        link(h, nil)
        let id = h.session.id
        await #expect(throws: SessionActionError.managerHasNoPR("set-autonomy")) {
            _ = try await h.tracker.setMergeSetting(sessionID: id, to: .ship)
        }
        await #expect(throws: SessionActionError.managerHasNoPR("add-merge-label")) {
            _ = try await h.tracker.addMergeLabel(sessionID: id)
        }
        await #expect(throws: SessionActionError.managerHasNoPR("mark-wip")) {
            _ = try await h.tracker.markWIP(sessionID: id)
        }
        await #expect(throws: SessionActionError.managerHasNoPR("retry-auto-merge")) {
            _ = try await h.tracker.retryAutoMerge(sessionID: id)
        }
        #expect(h.shell.calls.isEmpty)
        #expect(mode(h) == nil)
    }

    /// Ship was for #42. Linking #43 starts over, and going back to #42 finds
    /// what was chosen for it, unless #43 got a choice of its own meanwhile.
    @Test func theSettingStaysWithThePRItWasChosenFor() async throws {
        let h = try await manager(.ship)
        link(h, Self.otherPRURL)
        #expect(mode(h) == .ask)
        let green = Base.pr(labeled: false, reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"])
        #expect(h.tracker.evaluateAutoMerge(
            session: current(h), byURL: [Self.otherPRURL: green]).dispatch == .none)
        #expect(merges(h).isEmpty)
        link(h, nil)
        #expect(mode(h) == nil)
        link(h, Base.prURL)
        #expect(mode(h) == .ship)
    }

    /// The repo moved: Crow rewrites the link, and it is still the same PR.
    @Test func aRewrittenLinkKeepsTheSetting() async throws {
        final class Redirect: ShellRunner, @unchecked Sendable {
            func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
                args.count > 2 && args[2].hasPrefix("repos/") ? "acme/tools\n" : ""
            }
        }
        let old = "https://github.com/before/tools/pull/42"
        let state = AppState()
        let session = Session(name: "Manager 2", kind: .manager, mergeSetting: .init(
            mode: .ship, source: .set, label: .init(prURL: old, present: true)))
        state.sessions = [session]
        state.links[session.id] = [SessionLink(sessionID: session.id, label: "PR", url: old, linkType: .pr)]
        let store = Base.tempStore()
        store.mutate { $0.sessions = [session] }
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(shellRunner: Redirect()), store: store)
        await tracker.reconciler.canonicalizeAliasedPRLinks(knownPRURLs: [Base.prURL])
        #expect(state.links[session.id]?.first?.url == Base.prURL)
        #expect(tracker.autonomy(for: state.sessions[0])?.mode == .ship)
        #expect(store.data.sessions[0].mergeSetting?.label == .init(prURL: Base.prURL, present: true))
    }

    // MARK: - Merging

    @Test func onlyShipMergesAndOncePerPR() async throws {
        for setting in [SessionAutonomy.ship, .ask, .hold] {
            let h = try await manager(setting)
            for _ in 0..<2 {
                h.tracker.autoMerge.applyAutoMerge(viewerPRs: [
                    Base.pr(labeled: setting == .ship, reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"]),
                ])
                try await Base.drain(h)
            }
            #expect(merges(h).count == (setting == .ship ? 1 : 0), "\(setting)")
            #expect(merges(h).allSatisfy { $0.contains("--match-head-commit") })
        }
    }

    /// The authorship check is the same one, and the chip says what is missing.
    @Test func withoutATrailerShipDoesNotMergeAndTheChipSaysWhy() async throws {
        let h = try await manager(.ship)
        h.shell.crowSession = nil
        h.tracker.applyPRStatuses(viewerPRs: [Self.approved])
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.approved])
        try await Base.drain(h)
        #expect(merges(h).isEmpty)
        let chip = try #require(h.state.autoMergeState[h.session.id])
        #expect(chip.phase == .blocked && chip.reason == "no-crow-session-trailer")
        #expect(chip.message.contains("Crow-Session trailer"))
        #expect(chip.message.contains("crow retry-auto-merge"))
    }

    /// Approved on Ask me: it waits for the operator, on its row and in the Inbox.
    @Test func anApprovedAskMePRNeedsTheOperator() async throws {
        let h = try await manager()
        let green = Base.pr(labeled: false, reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"])
        h.tracker.applyPRStatuses(viewerPRs: [green])
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [green])
        try await Base.waitFor { h.state.mergeAsks[h.session.id] != nil }
        let needs = SessionNeeds.needs(for: current(h), appState: h.state, config: AppConfig(), now: Date())
        #expect(needs.map(\.kind).contains(.mergeAsk))
        #expect(merges(h).isEmpty)
        // Unlinked, it asks nothing.
        link(h, nil)
        h.tracker.applyPRStatuses(viewerPRs: [green])
        #expect(h.state.mergeAsks[h.session.id] == nil)
    }

    @Test func aManagerAndAWorkSessionShareOneSettingAndOneMerge() async throws {
        // The Manager's own default is stricter than the work session's Ship,
        // and doesn't beat a Ship somebody chose.
        // First in the list: the work session still answers for the PR.
        let h = try await sharedWithAManagerFirst()
        let manager = h.state.sessions[0]
        #expect(h.tracker.owningSession(linkingPR: Base.prURL)?.id == h.session.id)
        func modes() -> [SessionAutonomy?] { h.state.sessions.map { h.tracker.autonomy(for: $0)?.mode } }
        #expect(modes() == [.ship, .ship])

        for (id, to) in [(manager.id, SessionAutonomy.hold), (h.session.id, .ask), (manager.id, .ship)] {
            _ = try await h.tracker.setMergeSetting(sessionID: id, to: to)
            #expect(modes() == [to, to])
        }
        // Neither loosens it through the other.
        _ = try await h.tracker.setMergeSetting(sessionID: manager.id, to: .hold)
        for (caller, target) in [(manager.id, h.session.id), (h.session.id, manager.id)] {
            await #expect(throws: SessionActionError.self) {
                _ = try await h.tracker.setMergeSetting(sessionID: target, to: .ship, caller: caller)
            }
        }
        _ = try await h.tracker.setMergeSetting(sessionID: manager.id, to: .ship)
        for _ in 0..<2 {
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.approved])
            try await Base.drain(h)
        }
        #expect(merges(h).count == 1)
    }

    /// With the Manager first in the list, the work session still gets the
    /// merge and its notification.
    @Test func aPollCreditsASharedPRsMergeToTheWorkSession() async throws {
        let h = try await sharedWithAManagerFirst()
        let green = Base.pr(reviewDecision: "APPROVED", latestReviewStates: ["APPROVED"])
        var told: [UUID] = []
        h.tracker.onAutoMergeEnabled = { id, _, _ in told.append(id) }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [green])
        try await Base.drain(h)
        #expect(merges(h).count == 1)
        #expect(told == [h.session.id])
        #expect(h.state.sessions.map { $0.autoMergeEnabledAt != nil } == [false, true])
    }

    /// Ship set from the Manager merges at once, for the work session too.
    @Test(arguments: [false, true])
    func shipFromTheManagerCreditsTheWorkSession(byLabelVerb: Bool) async throws {
        let h = try await sharedWithAManagerFirst()
        let manager = h.state.sessions[0].id
        var told: [UUID] = []
        h.tracker.onAutoMergeEnabled = { id, _, _ in told.append(id) }
        h.tracker.autoMerge.targetedPRFetch = { _ in .init(prs: [Self.approved], complete: true, events: []) }
        if byLabelVerb {
            _ = try await h.tracker.addMergeLabel(sessionID: manager)
        } else {
            _ = try await h.tracker.setMergeSetting(sessionID: manager, to: .ship)
        }
        try await Base.drain(h)
        #expect(merges(h).count == 1)
        #expect(told == [h.session.id])
    }

    /// Ship, with a Manager that links the same PR listed before the session.
    func sharedWithAManagerFirst() async throws -> Base.Harness {
        let h = Base.harness(setting: .ship, shell: GitHub(labels: ["crow:merge"], latestReviewStates: ["APPROVED"]))
        h.shell.crowSession = h.session.id
        let manager = Session(name: "Manager 2", kind: .manager)
        h.state.sessions.insert(manager, at: 0)
        h.state.links[manager.id] = [SessionLink(sessionID: manager.id, label: "PR", url: Base.prURL, linkType: .pr)]
        h.tracker.store.mutate { $0.sessions = h.state.sessions }
        return h
    }

    /// The review was answered with a commit, so the reviewer is asked again,
    /// but not while the work session's agent still works, however idle the
    /// Manager is. A Manager's own PR has only the Manager to wait for.
    @Test func anIdleManagerDoesNotReRequestReviewWhileTheWorkSessionWorks() async throws {
        let fixed = PRRecord(
            number: 42, url: Base.prURL, state: "OPEN", mergeable: "MERGEABLE", mergeStateStatus: "BLOCKED",
            reviewDecision: "CHANGES_REQUESTED", isDraft: false, headRefName: "feature/x", headRefOid: "abc1234",
            baseRefName: "main", repoNameWithOwner: "acme/tools", labels: [], checksState: "SUCCESS",
            latestReviewStates: ["CHANGES_REQUESTED"], lastChangesRequestedAt: Date(timeIntervalSince1970: 1_000),
            lastSubstantiveCommitAt: Date(timeIntervalSince1970: 2_000),
            changesRequestedReviewerLogins: ["reviewer"])
        for (shared, activity, asks) in [
            (true, AgentActivityState.working, false), (true, .done, true), (false, .done, true), (false, .working, false),
        ] {
            let h = shared ? try await sharedWithAManagerFirst() : try await manager()
            h.tracker.autoReRequestReviewProvider = { true }
            if shared {
                let pane = SessionTerminal(sessionID: h.session.id, name: "Claude", cwd: "/work", isManaged: true)
                h.state.terminals[h.session.id] = [pane]
                h.state.terminalReadiness[pane.id] = .agentLaunched
            }
            h.state.hookState(for: h.session.id).activityState = activity
            h.tracker.autoReReview.applyAutoReRequestReview(viewerPRs: [fixed])
            for _ in 0..<50 where !h.shell.calls.contains(where: { $0.contains("--add-reviewer") }) {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            #expect(h.shell.calls.contains { $0.contains("--add-reviewer") } == asks, "\(shared) \(activity)")
        }
    }

    /// Where the merge train acts, Merge PR puts a Manager's PR on it.
    @Test func theMergeTrainTakesIt() async throws {
        let h = try await manager()
        #expect(h.tracker.owningSession(linkingPR: Base.prURL)?.id == h.session.id)
        let train = MergeTrain(
            appState: h.state,
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("crow-2089-\(UUID().uuidString)"),
            shell: h.shell, enabledProvider: { false })
        train.tickAfterActions = false
        train.settingsProvider = { MergeTrainSettings(actingRepos: ["acme/tools"]) }
        h.tracker.attach(train, autoRespond: nil)
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        let outcome = h.tracker.evaluateAutoMerge(session: current(h), byURL: [Base.prURL: Self.approved])
        #expect(outcome.dispatch == .none && outcome.skip == "#42:merge-train")
        let pr = CIQueuePR(
            number: 42, url: Base.prURL, title: "x", createdAt: Date(), head: "abc1234", headRef: "feature/x",
            review: "APPROVED")
        #expect(await train.crowAuthoredProvider(pr, h.session.id) == .success(true))
        train.onMerged?(h.session.id, pr, false)
        #expect(h.state.autoMergeState[h.session.id]?.phase == .merged)
    }

    // MARK: - Polling

    enum Signal: String, CaseIterable, Sendable { case changesRequested, failingChecks, conflict }

    static func pr(_ signal: Signal?, state: String = "OPEN") -> PRRecord {
        PRRecord(
            number: 42, url: Base.prURL, state: state,
            mergeable: signal == .conflict ? "CONFLICTING" : "MERGEABLE",
            mergeStateStatus: signal == .conflict ? "DIRTY" : signal == nil ? "CLEAN" : "BLOCKED",
            reviewDecision: signal == .changesRequested ? "CHANGES_REQUESTED" : "REVIEW_REQUIRED", isDraft: false,
            headRefName: "feature/x", headRefOid: "abc1234", baseRefName: "main", repoNameWithOwner: "acme/tools",
            labels: [], checksState: signal == .failingChecks ? "FAILURE" : "SUCCESS",
            failedCheckNames: signal == .failingChecks ? ["build"] : [],
            latestReviewStates: signal == .changesRequested ? ["CHANGES_REQUESTED"] : [],
            lastChangesRequestedAt: signal == .changesRequested ? Date(timeIntervalSince1970: 2_000) : nil,
            lastSubstantiveCommitAt: Date(timeIntervalSince1970: 1_000))
    }

    /// Two quiet polls, then two with the signal, with every toggle on. The
    /// work session is the control: it does get its prompt or its rebase.
    @Test(arguments: Signal.allCases, [SessionKind.manager, .work])
    func aPollPromptsAndRebasesNothing(signal: Signal, kind: SessionKind) async throws {
        let h = Base.harness(kind: kind)
        h.tracker.autoMergeWatcherEnabledProvider = { false }
        h.tracker.autoRebaseAndResolveConflictsProvider = { true }
        h.tracker.respondToChangesRequestedProvider = { true }
        let pane = AutonomySeedDeliveryTests.Pane()
        let coordinator = AutoRespondCoordinator(
            appState: h.state, providerManager: ProviderManager(shellRunner: h.shell),
            settingsProvider: { AutoRespondSettings(respondToChangesRequested: true, respondToFailedChecks: true) },
            delivery: .init(
                canSend: { _ in true }, deliver: { _, text in pane.delivered.append(text) },
                paneCommand: { _ in pane.command }))
        // As crowd's pane is: a Manager's isn't managed (ADR 0013). A managed
        // one here too, so a prompt that is only undeliverable would show.
        let terminal = SessionTerminal(sessionID: h.session.id, name: "Claude", cwd: "/work", isManaged: true)
        h.state.terminals[h.session.id] = [terminal]
        h.state.terminalReadiness[terminal.id] = .agentLaunched
        var transitions: [PRStatusTransition] = []
        h.tracker.onPRStatusTransitions = { transitions += $0; coordinator.handle($0) }
        var rebasePrompts = 0
        h.tracker.onAutoRebaseConflicts = { _, _, _ in rebasePrompts += 1 }

        var rebased = false
        for pr in [Self.pr(nil), Self.pr(nil), Self.pr(signal), Self.pr(signal)] {
            h.tracker.applyPRStatuses(viewerPRs: [pr])
            rebased = rebased || h.tracker.autoRebaseInFlight.contains(Base.prURL)
            await Base.settle()
        }

        if kind == .manager {
            #expect(transitions.isEmpty && pane.delivered.isEmpty && coordinator.held.isEmpty)
            #expect(!rebased && rebasePrompts == 0)
            #expect(h.state.autoRebaseState[h.session.id] == nil)
            #expect(!h.shell.calls.contains { $0.contains("update-branch") })
        } else if signal == .conflict {
            #expect(rebased)
        } else {
            #expect(!transitions.isEmpty && !pane.delivered.isEmpty)
        }
        // Shown all the same.
        let status = try #require(h.state.prStatus[h.session.id])
        #expect(status.isOpen)
        switch signal {
        case .changesRequested: #expect(status.reviewStatus == .changesRequested)
        case .failingChecks: #expect(status.checksPass == .failing)
        case .conflict: #expect(status.mergeable == .conflicting)
        }
    }

    /// A transition some other caller makes for a Manager goes nowhere either.
    @Test func theCoordinatorSkipsAManager() {
        let f = AutonomySeedDeliveryTests().fixture(kind: .manager)
        for kind in [PRStatusTransition.Kind.changesRequested, .checksFailing] {
            f.coordinator.handle([PRStatusTransition(
                kind: kind, sessionID: f.session.id, prURL: Base.prURL, prNumber: 42, headSha: "abc1234")])
        }
        #expect(f.pane.delivered.isEmpty && f.coordinator.held.isEmpty)
    }

    @Test func aMergedPRLeavesTheManagerOpenAndIsNotReadAgain() async throws {
        let h = try await manager(.ship)
        #expect(h.tracker.boardPoller.collectSessionPRURLs() == [Base.prURL])
        h.tracker.applyPRStatuses(viewerPRs: [Self.pr(nil, state: "MERGED")])
        #expect(current(h).status == .active)
        #expect(h.state.prStatus[h.session.id]?.isMerged == true, "what hides the merge setting")
        #expect(h.tracker.boardPoller.collectSessionPRURLs().isEmpty)
        #expect(merges(h).isEmpty)
        // The next PR starts afresh, with nothing of the merged one on it.
        link(h, Self.otherPRURL)
        h.tracker.applyPRStatuses(viewerPRs: [Self.pr(nil)])
        #expect(h.state.prStatus[h.session.id] == nil)
        #expect(h.tracker.boardPoller.collectSessionPRURLs() == [Self.otherPRURL])
        #expect(mode(h) == .ask)
    }

    @Test func aManagersPRIsReviewedInASelfReviewRepo() {
        let manager = Session(name: "Manager 2", kind: .manager)
        let job = Session(name: "nightly", kind: .job)
        let link = SessionLink(sessionID: manager.id, label: "PR", url: Base.prURL, linkType: .pr)
        #expect(SelfReviewKickoff.workSessionPRURLs(sessions: [manager, job], links: { _ in [link] }) == [Base.prURL])
        #expect(SelfReviewKickoff.workSessionPRURLs(sessions: [job], links: { _ in [link] }).isEmpty)
        #expect(SelfReviewKickoff.workSessionPRURLs(sessions: [manager], links: { _ in [] }).isEmpty)
    }

    // MARK: - The header's buttons

    typealias Direct = QuickActionDirectMergeTests

    /// The fixture's session as a terminal Manager, its agent's pane unmanaged
    /// as crowd makes it.
    func terminalManager(pane: Bool = true) -> Direct.Fixture {
        let f = Direct().fixture()
        f.appState.sessions[0].kind = .manager
        f.appState.terminals[f.session.id] = pane
            ? [SessionTerminal(sessionID: f.session.id, name: "Manager", cwd: "/work", command: "claude")] : []
        return f
    }

    @Test func mergePRMergesAManagersPR() async {
        let f = terminalManager()
        #expect(f.coordinator.supportsDirectMerge(sessionID: f.session.id))
        let result = await f.coordinator.mergePRDirectly(sessionID: f.session.id, expectedHeadSha: Direct.Host.head)
        guard case .merged(prNumber: 7, method: .squash, _) = result else {
            Issue.record("\(result)")
            return
        }
        #expect(f.host.merges.count == 1)
        #expect(f.appState.sessions[0].status == .active)
    }

    @Test func aButtonsPromptReachesATerminalManager() {
        let f = terminalManager()
        #expect(AutoRespondCoordinator.canDispatchQuickActions(f.appState.sessions[0], appState: f.appState))
        #expect(f.coordinator.dispatchManual(action: .fixChecks, sessionID: f.session.id) == .sent)
        #expect(f.pane.delivered.count == 1)
    }

    /// At a shell the prompt would run as commands.
    @Test func aButtonsPromptIsRefusedAtAShellOrWithNoPane() {
        let shell = terminalManager()
        shell.pane.command = "zsh"
        #expect(shell.coordinator.dispatchManual(action: .fixChecks, sessionID: shell.session.id) == .surfaceNotReady)
        #expect(shell.pane.delivered.isEmpty && shell.coordinator.held.isEmpty)
        let none = terminalManager(pane: false)
        #expect(!AutoRespondCoordinator.canDispatchQuickActions(none.appState.sessions[0], appState: none.appState))
        #expect(none.coordinator.dispatchManual(action: .fixChecks, sessionID: none.session.id) == .noManagedTerminal)
        #expect(none.pane.delivered.isEmpty)
    }
}
