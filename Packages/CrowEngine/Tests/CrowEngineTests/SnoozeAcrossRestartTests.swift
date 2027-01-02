import Foundation
import Testing
import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1987: what a snoozed session already needed the operator for wakes
/// nothing after a crowd restart, however long Crow takes to find it again.
/// The PR verdicts are in memory, so a restart here is a new `IssueTracker`
/// and a new snooze controller over an `AppState` whose verdicts are gone.
/// The real watchers run on a clock of their own, with git and `gh` faked.
@Suite("A snooze across a crowd restart (crow#1987)")
@MainActor
struct SnoozeAcrossRestartTests {
    typealias Clock = SessionSnoozeControllerTests.Clock

    /// A worktree that is behind its base, and dirty or clean.
    final class Worktree: BranchUpdating, @unchecked Sendable {
        var dirty = true
        func behindBase(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> BaseBehindState { dirty ? .behind(1) : .upToDate }
        func baseBehindSince(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> BaseBehindSince { .notBehind }
        func mergeConflictsWithBase(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> BaseConflictState { .clean }
        func rebaseOntoBase(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> RebaseOutcome { .dirtyWorktree }
        func mergeBaseIntoBranch(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> RebaseOutcome { .dirtyWorktree }
    }

    /// Answers the read of the PR's commits, and refuses to merge.
    struct FakeGH: ShellRunner {
        let sessionID: UUID
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            guard args.contains(where: { $0.hasSuffix("/pulls/7/commits") }) else {
                throw ShellRunnerError.nonZeroExit(exitCode: 1, output: "HTTP 502")
            }
            return #"[{"sha":"abc","commit":{"message":"x\n\nCrow-Session: "# + sessionID.uuidString + #""}}]"#
        }
    }

    @MainActor
    final class Crow {
        let appState = AppState()
        let clock = Clock()
        let worktree = Worktree()
        let id: UUID
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("crow-1987-\(UUID().uuidString)")
        var tracker: IssueTracker!
        var snooze: SessionSnoozeController!
        /// Whether GitHub answers.
        var online = true
        private var attempts: [@MainActor () async -> Void] = []

        init() {
            var session = Session(
                name: "feature", kind: .work, provider: .github, mergeSetting: .chosen(.ship))
            session.createdAt = clock.now
            session.updatedAt = clock.now
            id = session.id
            appState.sessions = [session]
            appState.links[id] = [SessionLink(
                sessionID: id, label: "PR #7", url: "https://github.com/acme/tools/pull/7", linkType: .pr)]
            appState.worktrees[id] = [SessionWorktree(
                sessionID: id, repoName: "tools", repoPath: "/none/tools", worktreePath: "/none/tools-7",
                branch: "feature", isPrimary: true)]
            restart()
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        var session: Session { appState.sessions[0] }
        var pr: PRRecord {
            PRRecord(
                number: 7, url: "https://github.com/acme/tools/pull/7", state: "OPEN", mergeable: "MERGEABLE",
                mergeStateStatus: "BLOCKED", headRefName: "feature", headRefOid: "abc", baseRefName: "main",
                repoNameWithOwner: "acme/tools")
        }

        /// A new crowd: only what is on the session outlives the old one.
        func restart() {
            attempts = []
            appState.prStatus = [:]
            appState.autoRebaseState = [:]
            appState.autoMergeState = [:]
            tracker = IssueTracker(
                appState: appState, providerManager: ProviderManager(shellRunner: FakeGH(sessionID: id)),
                store: JSONStore(directory: directory))
            tracker.mergeIO.git = worktree
            tracker.mergeIO.now = { [clock] in clock.now }
            tracker.mergeIO.spawn = { [unowned self] in attempts.append($0) }
            tracker.autoMergeWatcherEnabledProvider = { false }
            tracker.autoRebaseAndResolveConflictsProvider = { true }
            tracker.modernizeAfterDaysProvider = { 0 }
            snooze?.stop()
            snooze = SessionSnoozeController(appState: appState, store: nil, now: { [clock] in clock.now })
            snooze.config = { AppConfig() }
            snooze.unsettledNeeds = { [unowned self] in tracker.unsettledNeeds(for: $0) }
            snooze.start()
        }

        /// The snooze check every 30 s and the board poll every minute.
        func run(minutes: Int) async {
            for half in 0..<(minutes * 2) {
                if online, half.isMultiple(of: 2) {
                    tracker.reconciler.applySecondPROffers(viewerPRs: [pr])
                    tracker.applyPRStatuses(viewerPRs: [pr])
                    while !attempts.isEmpty { await attempts.removeFirst()() }
                }
                snooze.tick()
                clock.advance(30)
            }
        }

        var stuck: Bool { appState.autoRebaseState[id]?.phase == .blocked }
        func setAside() throws { try snooze.snooze(sessionID: id, until: SessionSnooze.indefiniteUntil, wakeOn: []) }
    }

    @Test("A rebase that was stuck before the restart doesn't wake it, and its hold stays")
    func stuckRebase() async throws {
        let c = Crow()
        defer { c.snooze.stop() }
        await c.run(minutes: 40)
        #expect(c.stuck)
        try c.setAside()
        #expect(c.session.snoozeKnownNeeds == [.rebaseStuck: ["dirty-worktree"]])

        c.restart()
        await c.run(minutes: 10)
        #expect(!c.stuck, "Crow hasn't found it again yet")
        #expect(c.session.snoozeKnownNeeds == [.rebaseStuck: ["dirty-worktree"]])
        await c.run(minutes: 40)
        #expect(c.stuck)
        #expect(c.session.isHeld)
        #expect(c.session.lastSnoozeWakeAt == nil)

        // It clears, and comes back: that is news.
        c.worktree.dirty = false
        await c.run(minutes: 40)
        #expect(!c.stuck)
        #expect(c.session.snoozeKnownNeeds == [:])
        c.worktree.dirty = true
        await c.run(minutes: 60)
        #expect(c.session.lastSnoozeWakeReason == .rebaseStuck)
    }

    @Test("Nor does it wake a paused session on its first start after the upgrade")
    func migrated() async throws {
        let c = Crow()
        defer { c.snooze.stop() }
        // As `PausedSessionMigration` leaves it: nothing says what was there.
        c.appState.sessions[0].snoozedUntil = SessionSnooze.indefiniteUntil
        c.appState.sessions[0].snoozedAt = c.clock.now
        await c.run(minutes: 50)
        #expect(c.stuck)
        #expect(c.session.isHeld)
        #expect(c.session.snoozeKnownNeeds == [.rebaseStuck: ["dirty-worktree"]])
    }

    @Test("GitHub can stay out of reach for as long as it likes")
    func offline() async throws {
        let c = Crow()
        defer { c.snooze.stop() }
        await c.run(minutes: 40)
        try c.setAside()
        c.restart()
        c.online = false
        await c.run(minutes: 120)
        #expect(c.session.snoozeKnownNeeds == [.rebaseStuck: ["dirty-worktree"]])
        // Snoozed again before Crow has read the PR.
        try c.setAside()
        c.online = true
        await c.run(minutes: 50)
        #expect(c.stuck)
        #expect(c.session.isHeld)
    }

    @Test("One that gets stuck after the snooze began still wakes it, across a restart or not", arguments: [true, false])
    func newlyStuck(restarts: Bool) async throws {
        let c = Crow()
        defer { c.snooze.stop() }
        c.worktree.dirty = false
        await c.run(minutes: 10)
        try c.setAside()
        #expect(c.session.snoozeKnownNeeds == [:])
        c.worktree.dirty = true
        if restarts { c.restart() }
        await c.run(minutes: 60)
        #expect(c.session.lastSnoozeWakeReason == .rebaseStuck)
    }

    @Test("Snoozed while Crow still retries, it wakes when Crow gives up")
    func stillTrying() async throws {
        let c = Crow()
        defer { c.snooze.stop() }
        await c.run(minutes: 6)
        #expect(!c.stuck)
        #expect(c.tracker.unsettledNeeds(for: c.session)[.rebaseStuck] == .trying)
        try c.setAside()
        await c.run(minutes: 40)
        #expect(c.session.lastSnoozeWakeReason == .rebaseStuck)
    }

    @Test("A session idle for a week whose rebase Crow still retries stays out of Later")
    func idleWhileTrying() async throws {
        let c = Crow()
        defer { c.snooze.stop() }
        c.clock.advance(SessionSnooze.idleLimit)
        c.restart()
        await c.run(minutes: 50)
        #expect(c.stuck)
        #expect(!c.session.isSnoozed)
        #expect(c.session.lastSnoozeWakeAt == nil, "not moved and woken again")
    }

    // MARK: - The other verdicts

    @Test("A merge is settled once Crow has judged the PR on what GitHub says now")
    func merge() {
        let c = Crow()
        defer { c.snooze.stop() }
        c.tracker.autoMergeWatcherEnabledProvider = { true }
        func unsettled() -> NeedUnsettled? { c.tracker.unsettledNeeds(for: c.session)[.mergeBlocked] }
        #expect(unsettled() == .unread)

        c.tracker.previousPRStatus[c.id] = PRStatus(mergeable: .mergeable, headSha: "abc")
        #expect(unsettled() == .undecided, "read, and not judged")
        c.appState.autoMergeState[c.id] = AutoMergeState(
            phase: .stalled, reason: "merge-gate", message: "Checks run.", permanent: false)
        #expect(unsettled() == nil)
        c.tracker.previousPRStatus[c.id] = PRStatus(mergeable: .unknown, headSha: "abc")
        #expect(unsettled() == .undecided, "GitHub is still working out whether it merges")
        c.tracker.previousPRStatus[c.id] = PRStatus(mergeable: .mergeable, headSha: "abc")
        c.tracker.autoMerge.mergeFailureCounts["\(c.pr.url)\nabc"] = 1
        #expect(unsettled() == .trying)

        c.tracker.previousPRStatus[c.id] = PRStatus(mergeable: .merged, headSha: "abc", isOpen: false)
        #expect(unsettled() == nil, "a merged PR needs nothing")
    }

    @Test("An Ask me PR is unsettled until its reviews were read")
    func ask() {
        let c = Crow()
        defer { c.snooze.stop() }
        c.appState.sessions[0].mergeSetting = .chosen(.ask)
        c.tracker.previousPRStatus[c.id] = PRStatus(mergeable: .mergeable, headSha: "abc")
        #expect(c.tracker.unsettledNeeds(for: c.session)[.mergeAsk] == .undecided)
        let approved = PRRecord(
            number: 7, url: c.pr.url, state: "OPEN", mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
            reviewDecision: "APPROVED", headRefName: "feature", headRefOid: "abc", baseRefName: "main",
            repoNameWithOwner: "acme/tools")
        c.tracker.applyMergeAsk(sessionID: c.id, byURL: [approved.url: approved])
        #expect(c.tracker.unsettledNeeds(for: c.session)[.mergeAsk] == nil)
    }

    @Test("A review Crow stopped prompting about stays so while the agent is busy")
    func reviewStopped() {
        let c = Crow()
        defer { c.snooze.stop() }
        c.tracker.respondToChangesRequestedProvider = { true }
        let at = c.clock.now
        let status = PRStatus(
            reviewStatus: .changesRequested, mergeable: .mergeable, headSha: "abc", lastChangesRequestedAt: at)
        c.tracker.previousPRStatus[c.id] = status
        #expect(c.tracker.unsettledNeeds(for: c.session)[.reviewStopped] == nil)
        c.appState.links[c.id]?[0].changesRequestedPrompts = ChangesRequestedPrompts(
            reviewedAt: at, prompts: ChangesRequestedPrompts.limit, lastPromptAt: at)
        #expect(c.tracker.unsettledNeeds(for: c.session)[.reviewStopped] == .undecided)
    }

    @Test("Second PRs are unread until a poll has looked for them")
    func secondPR() {
        let c = Crow()
        defer { c.snooze.stop() }
        #expect(c.tracker.unsettledNeeds(for: c.session)[.secondPR] == .unread)
        c.tracker.reconciler.applySecondPROffers(viewerPRs: [])
        #expect(c.tracker.unsettledNeeds(for: c.session)[.secondPR] == nil)
    }

    // MARK: - The live-state push's stuck reasons (crow#1928)

    @Test("A rebase reads as unsettled after a restart until its first verdict, and never again after it")
    func unsettledRebase() async {
        let c = Crow()
        defer { c.snooze.stop() }
        func unsettled() -> [String] { c.tracker.unsettledStuckReasons(for: c.session) }
        #expect(unsettled() == IssueTracker.prStuckReasons.sorted(), "unread")
        // The poll starts a rebase, which hasn't said anything yet.
        c.tracker.mergeIO.spawn = { _ in }
        c.tracker.applyPRStatuses(viewerPRs: [c.pr])
        #expect(unsettled() == ["auto_rebase_stuck"])
        c.tracker.autoRebaseInFlight = []
        #expect(unsettled() == [])
        // A later attempt mustn't hold back what else changed on the PR.
        c.tracker.autoRebaseInFlight = [c.pr.url]
        #expect(c.tracker.unsettledNeeds(for: c.session)[.rebaseStuck] == .trying)
        #expect(unsettled() == [])
        // A restart starts over.
        c.restart()
        #expect(unsettled() == IssueTracker.prStuckReasons.sorted())
    }

    @Test("A stopped review prompt is unsettled until Crow shows it, and known after that")
    func unsettledReviewStop() {
        let c = Crow()
        defer { c.snooze.stop() }
        c.tracker.respondToChangesRequestedProvider = { true }
        let at = c.clock.now
        c.tracker.previousPRStatus[c.id] = PRStatus(
            reviewStatus: .changesRequested, mergeable: .mergeable, headSha: "abc", lastChangesRequestedAt: at)
        c.appState.links[c.id]?[0].changesRequestedPrompts = ChangesRequestedPrompts(
            reviewedAt: at, prompts: ChangesRequestedPrompts.limit, lastPromptAt: at)
        #expect(c.tracker.unsettledStuckReasons(for: c.session) == ["waiting_on_input"])
        c.appState.reviewPromptStops[c.id] = ReviewPromptStop(message: "Stopped.", since: at)
        #expect(c.tracker.unsettledStuckReasons(for: c.session) == [])
        c.appState.reviewPromptStops[c.id] = nil
        #expect(c.tracker.unsettledStuckReasons(for: c.session) == [], "the agent is busy: an answer, not a gap")
    }

    @Test("An Ask me PR whose provider gives no reviews is settled: nothing will ever say it is approved")
    func askWithoutReviews() {
        let c = Crow()
        defer { c.snooze.stop() }
        let url = "https://gitlab.com/acme/tools/-/merge_requests/7"
        c.appState.sessions[0].mergeSetting = .chosen(.ask)
        c.appState.sessions[0].provider = .gitlab
        c.appState.links[c.id] = [SessionLink(sessionID: c.id, label: "MR !7", url: url, linkType: .pr)]
        let green = PRRecord(
            number: 7, url: url, state: "OPEN", mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
            headRefName: "feature", headRefOid: "abc", baseRefName: "main", repoNameWithOwner: "acme/tools",
            checksState: "SUCCESS")
        #expect(AutoMergeController.needsReviewRead(green))
        c.tracker.previousPRStatus[c.id] = PRStatus(mergeable: .mergeable, headSha: "abc")
        c.tracker.applyMergeAsk(sessionID: c.id, byURL: [url: green])
        #expect(c.tracker.unsettledStuckReasons(for: c.session) == [])
    }

    @Test("An agent that had exited stays known until it is up again, and wakes it if it exits after that")
    func exitedAgent() throws {
        let c = Crow()
        defer { c.snooze.stop() }
        let pane = SessionTerminal(sessionID: c.id, name: "Claude", cwd: "/work", isManaged: true)
        c.appState.terminals[c.id] = [pane]
        var commands: [UUID: String] = [pane.id: "zsh"]
        c.snooze.paneCommands = { commands }
        c.clock.advance(SessionSnooze.needsSettle)
        try c.setAside()
        #expect(c.session.snoozeKnownNeeds?[.agentExited] != nil)

        // The machine restarted: the pane isn't there, then its shell is.
        commands = [:]
        c.snooze.tick()
        c.appState.terminalReadiness[pane.id] = .shellReady
        commands = [pane.id: "zsh"]
        c.snooze.tick()
        #expect(c.session.snoozeKnownNeeds?[.agentExited] != nil)
        #expect(c.session.isSnoozed)

        c.appState.terminalReadiness[pane.id] = .agentLaunched
        commands = [pane.id: "claude"]
        c.snooze.tick()
        #expect(c.session.snoozeKnownNeeds?[.agentExited] == nil)
        commands = [pane.id: "zsh"]
        c.snooze.tick()
        c.snooze.tick()
        #expect(c.session.lastSnoozeWakeReason == .agentExited)
    }
}
