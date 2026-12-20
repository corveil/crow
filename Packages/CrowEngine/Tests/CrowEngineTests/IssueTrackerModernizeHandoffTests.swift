import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1811: a PR whose base has moved on without it for longer than
/// `modernizeAfterDays` goes to `/crow-modernize` instead of being rebased.
/// One hand-off per head, recorded on the PR link like the CROW-1453
/// conflict hand-off, so a restart, a partial poll or the up-to-date re-check
/// can't send it again.
///
/// Like ``IssueTrackerConflictHandoffTests``: sessions use `provider = .jira`
/// and have no worktree, so a dispatched `attemptRebase` can only log
/// `skipped:no-usable-worktree` and never runs git or `gh`. Whether a poll
/// *dispatched* is read off `autoRebaseInFlight`. The gate itself, with real
/// git, is in ``AutoRebaseModernizeGateTests``.
@Suite("Auto-rebase hands old PRs to /crow-modernize once per head (crow#1811)")
@MainActor
struct IssueTrackerModernizeHandoffTests {
    private static let prURL = "https://github.com/corveil/crow/pull/1811"
    private static let otherPRURL = "https://github.com/corveil/crow/pull/1"
    private static let head = "c0ffee"
    private static let day: TimeInterval = 86_400
    /// Whole seconds: `store.json` keeps ISO 8601 dates without fractions.
    private static let now = Date(timeIntervalSince1970: 1_766_000_000)
    private static let since = now - 20 * day

    private static func tempDir() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1811-\(UUID().uuidString)")
    }

    @MainActor
    private final class Harness {
        let state: AppState
        let store: JSONStore
        let tracker: IssueTracker
        let session: Session
        var modernizeAfterDays = 7
        var requests: [AutoRebaseModernizeRequest] = []
        var conflictPrompts = 0
        var stuckEvents: [AutoRebaseState] = []

        init(directory: URL, session existing: Session? = nil, links: [SessionLink]? = nil) {
            store = JSONStore(directory: directory)
            state = AppState()
            var session = existing ?? Session(name: "feature/x", kind: .work)
            session.provider = .jira
            self.session = session
            state.sessions = [session]
            let sessionLinks = links ?? [
                SessionLink(sessionID: session.id, label: "PR #1811", url: IssueTrackerModernizeHandoffTests.prURL,
                            linkType: .pr)
            ]
            state.links[session.id] = sessionLinks
            if links == nil {
                store.mutate { data in
                    data.sessions = [session]
                    data.links = sessionLinks
                }
            }
            tracker = IssueTracker(appState: state, providerManager: ProviderManager(), store: store)
            tracker.autoMergeWatcherEnabledProvider = { false }
            tracker.autoRebaseAndResolveConflictsProvider = { true }
            tracker.modernizeAfterDaysProvider = { [unowned self] in self.modernizeAfterDays }
            tracker.onAutoRebaseModernize = { [unowned self] in self.requests.append($0) }
            tracker.onAutoRebaseConflicts = { [unowned self] _, _, _ in self.conflictPrompts += 1 }
            tracker.onAutoRebaseStuck = { [unowned self] _, _, _, s in self.stuckEvents.append(s) }
        }

        var link: SessionLink? { state.links[session.id]?.first { $0.linkType == .pr } }
        var storedLink: SessionLink? { store.data.links.first { $0.linkType == .pr } }
        var chip: AutoRebaseState? { state.autoRebaseState[session.id] }

        /// What `attemptRebase` does when `baseBehindSince` is past the limit.
        func modernize(head: String = IssueTrackerModernizeHandoffTests.head) {
            let pr = IssueTrackerModernizeHandoffTests.behindPR(head: head)
            tracker.autoRebase.handleModernizeDue(
                headKey: "\(pr.url)\n\(pr.headRefOid)", session: session, pr: pr,
                baseBehindSince: IssueTrackerModernizeHandoffTests.since, afterDays: modernizeAfterDays,
                now: IssueTrackerModernizeHandoffTests.now)
        }

        func poll(_ prs: [PRRecord]) { tracker.applyPRStatuses(viewerPRs: prs) }

        var dispatched: Bool { tracker.autoRebaseInFlight.contains(IssueTrackerModernizeHandoffTests.prURL) }
    }

    /// Behind its base, no conflicts: the PR a clean rebase would update.
    private static func behindPR(
        url: String = prURL, head: String = head, state: String = "OPEN"
    ) -> PRRecord {
        PRRecord(
            number: url == prURL ? 1811 : 1, url: url, state: state,
            mergeable: "MERGEABLE", mergeStateStatus: "BEHIND",
            reviewDecision: "APPROVED", isDraft: false,
            headRefName: "feature/x", headRefOid: head, baseRefName: "main",
            repoNameWithOwner: "corveil/crow", labels: [])
    }

    // MARK: - The threshold

    @Test func dueOnlyPastTheLimitAndNeverAtZero() {
        let now = Self.now
        func due(_ age: TimeInterval, _ days: Int) -> Bool {
            AutoRebaseController.isModernizeDue(baseBehindSince: now - age, afterDays: days, now: now)
        }
        #expect(!due(6 * Self.day, 7))
        #expect(!due(7 * Self.day, 7), "exactly the limit is not past it")
        #expect(due(7 * Self.day + 1, 7))
        #expect(due(200 * Self.day, 7))
        #expect(!due(200 * Self.day, 0), "0 turns the check off")
        #expect(!due(-Self.day, 1), "a base commit dated in the future is not old")
        #expect(due(1 * Self.day + 1, 1))
    }

    // MARK: - The hand-off

    @Test func aHandOffIsRecordedOnThePRLinkInAppStateAndTheStore() {
        let h = Harness(directory: Self.tempDir())
        h.modernize()

        #expect(h.requests == [AutoRebaseModernizeRequest(
            sessionID: h.session.id, prURL: Self.prURL, prNumber: 1811,
            baseRefName: "main", baseBehindSince: Self.since, afterDays: 7)])
        let expected = AutoRebaseModernizeHandoff(
            headRefOid: Self.head, baseBehindSince: Self.since, handedOffAt: Self.now)
        #expect(h.link?.autoRebaseModernizeHandoff == expected)
        #expect(h.storedLink?.autoRebaseModernizeHandoff == expected)
    }

    @Test func theChipSaysWaitingOnModernizeAndNothingChimes() {
        let h = Harness(directory: Self.tempDir())
        h.modernize()

        #expect(h.chip?.phase == .stalled)
        #expect(h.chip?.reason == "waiting-on-modernize")
        #expect(h.chip?.permanent == false)
        #expect(h.chip?.message.contains("/crow-modernize") == true)
        #expect(h.chip?.message.contains(AutoRebaseController.AutoRebaseVerdict.day(Self.since)) == true)
        #expect(h.stuckEvents.isEmpty, "a hand-off is not a stuck rebase")
        #expect(h.conflictPrompts == 0)
    }

    @Test func theSameHeadIsHandedOffOnce() {
        let h = Harness(directory: Self.tempDir())
        h.modernize()
        h.modernize()
        h.modernize()
        #expect(h.requests.count == 1)
        #expect(h.chip?.reason == "waiting-on-modernize")
    }

    // MARK: - What must not send it again

    @Test func aPartialPollThatOmitsThePRDoesNotReSend() {
        let h = Harness(directory: Self.tempDir())
        let key = "\(Self.prURL)\n\(Self.head)"
        h.tracker.autoRebaseAttempted.insert(key)
        h.modernize()

        // Some PRs, not this one: the in-memory latch is pruned...
        h.poll([Self.behindPR(url: Self.otherPRURL, head: "aaaa")])
        #expect(!h.tracker.autoRebaseAttempted.contains(key))

        // ...but the next full poll neither rebases nor hands off again.
        h.poll([Self.behindPR()])
        #expect(!h.dispatched)
        #expect(h.tracker.autoRebaseAttempted.contains(key))
        #expect(h.requests.count == 1)
        #expect(h.chip?.reason == "waiting-on-modernize")
    }

    @Test func aRestartDoesNotReSendForTheSameHead() {
        let dir = Self.tempDir()
        let before = Harness(directory: dir)
        before.modernize()
        #expect(before.requests.count == 1)

        // A fresh daemon: new store over the same file, new tracker, empty
        // in-memory latches, no chips.
        let reloaded = JSONStore(directory: dir).data
        let after = Harness(directory: dir, session: before.session, links: reloaded.links)
        #expect(after.link?.autoRebaseModernizeHandoff == AutoRebaseModernizeHandoff(
            headRefOid: Self.head, baseBehindSince: Self.since, handedOffAt: Self.now))

        after.poll([Self.behindPR()])
        #expect(!after.dispatched)
        #expect(after.requests.isEmpty)
        // The chip comes back from the record, not from memory.
        #expect(after.chip?.reason == "waiting-on-modernize")
    }

    /// A head first latched "already on base" would otherwise be re-armed by
    /// the 15-minute re-check, as CROW-1453 found for conflicts.
    @Test func aHandOffDropsTheUpToDateRecheckForThatHead() {
        let h = Harness(directory: Self.tempDir())
        let key = "\(Self.prURL)\n\(Self.head)"
        h.tracker.autoRebaseUpToDateHeads[key] = AutoRebaseController.AutoRebaseUpToDateHead(
            mergeStateStatus: "BLOCKED", recheckAt: .distantPast)
        h.modernize()
        #expect(h.tracker.autoRebaseUpToDateHeads[key] == nil)
    }

    // MARK: - What clears the record

    @Test func aNewHeadClearsTheRecordAndIsUpdatedNormally() {
        let h = Harness(directory: Self.tempDir())
        h.modernize()

        h.poll([Self.behindPR(head: "newhead")])
        #expect(h.dispatched)
        #expect(h.link?.autoRebaseModernizeHandoff == nil)
        #expect(h.storedLink?.autoRebaseModernizeHandoff == nil)
        #expect(h.chip?.reason != "waiting-on-modernize")
    }

    @Test func aMergedOrClosedPRClearsTheRecord() {
        for state in ["MERGED", "CLOSED"] {
            let h = Harness(directory: Self.tempDir())
            h.modernize()
            h.poll([Self.behindPR(state: state)])
            #expect(h.link?.autoRebaseModernizeHandoff == nil, "\(state)")
            #expect(h.storedLink?.autoRebaseModernizeHandoff == nil, "\(state)")
            #expect(h.chip == nil, "\(state)")
        }
    }

    @Test func turningAutoRebaseOffClearsTheRecord() {
        let h = Harness(directory: Self.tempDir())
        h.modernize()
        h.tracker.autoRebaseAndResolveConflictsProvider = { false }
        h.poll([Self.behindPR()])
        #expect(h.link?.autoRebaseModernizeHandoff == nil)
        #expect(h.storedLink?.autoRebaseModernizeHandoff == nil)
        #expect(h.chip == nil)
    }

    /// With the setting at 0 nothing it recorded may hold a head back: the
    /// same head is dispatched exactly as it was before the setting existed.
    @Test func settingTheLimitToZeroClearsTheRecordAndUpdatesTheSameHead() {
        let h = Harness(directory: Self.tempDir())
        h.modernize()
        h.modernizeAfterDays = 0
        h.poll([Self.behindPR()])
        #expect(h.link?.autoRebaseModernizeHandoff == nil)
        #expect(h.storedLink?.autoRebaseModernizeHandoff == nil)
        #expect(h.dispatched)
        #expect(h.requests.count == 1)
        #expect(h.chip?.reason != "waiting-on-modernize")
    }

    @Test func aStillBehindPollOnTheSameHeadKeepsTheRecord() {
        let h = Harness(directory: Self.tempDir())
        h.modernize()
        h.poll([Self.behindPR()])
        #expect(h.link?.autoRebaseModernizeHandoff?.headRefOid == Self.head)
        #expect(!h.dispatched)
    }

    /// The two records are independent: a conflict hand-off on one head and a
    /// modernize hand-off are cleared by their own rules.
    @Test func theConflictRecordIsLeftAlone() {
        let h = Harness(directory: Self.tempDir())
        h.modernize()
        h.poll([Self.behindPR()])
        #expect(h.link?.autoRebaseConflictHandoff == nil)
        #expect(h.conflictPrompts == 0)
    }
}

// MARK: - The prompt and its delivery

/// The modernize prompt (crow#1811) and how `AutoRespondCoordinator` delivers
/// it: the same path, holds and review-session refusal as other automated
/// prompts. No tmux: delivery is stubbed.
@Suite("Modernize prompt and dispatch (crow#1811)")
@MainActor
struct ModernizePromptDispatchTests {
    private static let prURL = "https://github.com/corveil/crow/pull/1811"
    private static let now = Date(timeIntervalSince1970: 1_766_000_000)

    private static func request(sessionID: UUID = UUID(), url: String = prURL) -> AutoRebaseModernizeRequest {
        AutoRebaseModernizeRequest(
            sessionID: sessionID, prURL: url, prNumber: 1811, baseRefName: "main",
            baseBehindSince: now - 20 * 86_400, afterDays: 7)
    }

    private static func backend(_ provider: Provider) -> CodeBackend {
        ProviderManager().codeBackend(for: provider)!
    }

    // MARK: Prompt

    @Test func theRebasePromptIsOneLineAndNamesTheSkillTheStrategyAndTheLease() {
        let prompt = QuickActionPrompts.modernizePrompt(
            request: Self.request(), codeBackend: Self.backend(.github), prUpdateStrategy: .rebase,
            skillPath: QuickActionPrompts.modernizeSkillPath(devRoot: "/dev/root"), now: Self.now)

        #expect(prompt.hasSuffix("\n"))
        #expect(!prompt.dropLast().contains("\n"), "a newline mid-prompt submits half of it")
        #expect(prompt.contains("PR #1811 (\(Self.prURL))"))
        #expect(prompt.contains("`/crow-modernize \(Self.prURL) --strategy rebase`"))
        #expect(prompt.contains("/dev/root/.claude/skills/crow-modernize/SKILL.md"))
        #expect(prompt.contains("MODERNIZE, REWORK or CLOSE"))
        #expect(prompt.contains("--force-with-lease"))
        #expect(prompt.contains("(20 days, longer than Crow's 7-day modernize limit)"))
        #expect(prompt.contains("On REWORK or CLOSE, push nothing and close nothing"))
    }

    @Test func theMergePromptNeverAsksForAForcePush() {
        let prompt = QuickActionPrompts.modernizePrompt(
            request: Self.request(), codeBackend: Self.backend(.github), prUpdateStrategy: .merge,
            skillPath: QuickActionPrompts.modernizeSkillPath(devRoot: "/dev/root"), now: Self.now)

        #expect(prompt.contains("--strategy merge"))
        #expect(prompt.contains("Do not rebase or force-push"))
        #expect(!prompt.contains("--force-with-lease"))
    }

    @Test func gitLabSaysMR() {
        let prompt = QuickActionPrompts.modernizePrompt(
            request: Self.request(url: "https://gitlab.com/group/project/-/merge_requests/1811"),
            codeBackend: Self.backend(.gitlab), prUpdateStrategy: .rebase,
            skillPath: QuickActionPrompts.modernizeSkillRelativePath, now: Self.now)
        #expect(prompt.contains("MR #1811"))
        #expect(!prompt.contains("PR #1811"))
    }

    @Test func withoutADevRootTheSkillPathIsRelative() {
        #expect(QuickActionPrompts.modernizeSkillPath(devRoot: nil)
            == ".claude/skills/crow-modernize/SKILL.md")
        #expect(QuickActionPrompts.modernizeSkillPath(devRoot: "")
            == ".claude/skills/crow-modernize/SKILL.md")
    }

    // MARK: Dispatch

    final class Pane: @unchecked Sendable {
        var command: String? = "claude"
        var delivered: [String] = []
    }

    private struct Fixture {
        let state: AppState
        let session: Session
        let pane: Pane
        let coordinator: AutoRespondCoordinator
    }

    private func fixture(
        kind: SessionKind = .work, withTerminal: Bool = true, strategy: PRUpdateStrategy = .rebase
    ) -> Fixture {
        let state = AppState()
        let session = Session(name: "feature", kind: kind)
        state.sessions = [session]
        if withTerminal {
            let terminal = SessionTerminal(sessionID: session.id, name: "Claude", cwd: "/work", isManaged: true)
            state.terminals[session.id] = [terminal]
            state.terminalReadiness[terminal.id] = .agentLaunched
        }
        let pane = Pane()
        let coordinator = AutoRespondCoordinator(
            appState: state, providerManager: ProviderManager(),
            settingsProvider: { AutoRespondSettings() },
            prUpdateStrategyProvider: { _ in strategy },
            devRoot: "/dev/root",
            delivery: .init(
                canSend: { _ in true },
                deliver: { _, text in pane.delivered.append(text) },
                paneCommand: { _ in pane.command }))
        return Fixture(state: state, session: session, pane: pane, coordinator: coordinator)
    }

    @Test func itIsTypedIntoTheSessionsAgent() {
        let f = fixture()
        #expect(f.coordinator.dispatchModernize(Self.request(sessionID: f.session.id)) == .sent)
        #expect(f.pane.delivered.count == 1)
        #expect(f.pane.delivered.first?.contains("/crow-modernize \(Self.prURL) --strategy rebase") == true)
        #expect(f.pane.delivered.first?.contains("/dev/root/.claude/skills/crow-modernize/SKILL.md") == true)
    }

    @Test func itFollowsTheSessionsUpdateStrategy() {
        let f = fixture(strategy: .merge)
        #expect(f.coordinator.dispatchModernize(Self.request(sessionID: f.session.id)) == .sent)
        #expect(f.pane.delivered.first?.contains("--strategy merge") == true)
    }

    @Test func aReviewSessionIsRefused() {
        let f = fixture(kind: .review)
        #expect(f.coordinator.dispatchModernize(Self.request(sessionID: f.session.id)) == .forbiddenOnReviewSession)
        #expect(f.pane.delivered.isEmpty)
    }

    @Test func noTerminalIsReported() {
        let f = fixture(withTerminal: false)
        #expect(f.coordinator.dispatchModernize(Self.request(sessionID: f.session.id)) == .noManagedTerminal)
    }

    /// CROW-1540: a pane back at a shell would run the prompt as a command.
    @Test func anExitedAgentHoldsItInsteadOfTypingIntoTheShell() {
        let f = fixture()
        f.pane.command = "zsh"
        #expect(f.coordinator.dispatchModernize(Self.request(sessionID: f.session.id)) == .heldForAgentExited)
        #expect(f.pane.delivered.isEmpty)
        let held = f.coordinator.held[f.session.id] ?? []
        #expect(held.map(\.key) == ["modernize|\(Self.prURL)"])
        #expect(held.first?.reason == .agentExited)
    }
}
