import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1977: each session's PR has one merge setting, Ship, Ask me or Hold,
/// and crowd enforces it.
///
/// - The watcher merges a Ship PR once the merge gate passes, pinned to the
///   head the gate checked, and no other PR.
/// - `crow:merge` mirrors the setting, and a person changing the label on
///   GitHub changes the setting.
/// - A session may tighten its own setting and never loosen it.
/// - An approved Ask me PR waits on the operator.
/// - crow#1817's modes move to it once.
@Suite("The merge setting in crowd (crow#1977)")
@MainActor
struct SessionAutonomyEngineTests {
    /// A `gh` that answers the merge snapshot from a mutable PR and records
    /// every call. The writes change the PR, so a second `mark-wip` reads them.
    final class ScriptedGitHub: ShellRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        private var _isDraft: Bool
        private var _title: String
        private var _labels: [String]
        private let checksState: String
        /// The states of the PR's latest reviews, one reviewer each.
        private let latestReviewStates: [String]
        /// A call whose args contain one of these fails, as gh would, with
        /// `failureOutput`.
        private var _failing: Set<String>
        private let failureOutput: String
        /// What the PR reads as when asked whether its auto-merge is off.
        private var _autoMergeOff = false
        /// The session whose `Crow-Session` trailer the PR's commit carries,
        /// so a merge attempt gets past the authorship check.
        private var _crowSession: UUID?

        init(
            isDraft: Bool = false, title: String = "Add the thing", labels: [String] = [],
            checksState: String = "SUCCESS", latestReviewStates: [String] = [], failing: Set<String> = [],
            failureOutput: String = "GraphQL: Something went wrong"
        ) {
            _isDraft = isDraft
            _title = title
            _labels = labels
            self.checksState = checksState
            self.latestReviewStates = latestReviewStates
            _failing = failing
            self.failureOutput = failureOutput
        }

        var crowSession: UUID? {
            get { lock.withLock { _crowSession } }
            set { lock.withLock { _crowSession = newValue } }
        }

        var autoMergeOff: Bool {
            get { lock.withLock { _autoMergeOff } }
            set { lock.withLock { _autoMergeOff = newValue } }
        }

        /// Changeable, so an outage can end.
        var failing: Set<String> {
            get { lock.withLock { _failing } }
            set { lock.withLock { _failing = newValue } }
        }

        var calls: [[String]] { lock.withLock { recorded } }
        var isDraft: Bool { lock.withLock { _isDraft } }
        var title: String { lock.withLock { _title } }
        var labels: [String] { lock.withLock { _labels } }
        /// Calls that change the PR on GitHub.
        var writes: [[String]] {
            calls.filter { !($0.count > 2 && ($0[1] == "api" && $0[2] == "graphql" || $0[1] == "pr" && $0[2] == "view")) }
        }

        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            lock.withLock { recorded.append(args) }
            let failing = self.failing
            if args.contains(where: { arg in failing.contains { arg.contains($0) } }) {
                throw ShellRunnerError.nonZeroExit(exitCode: 1, output: failureOutput)
            }
            if args.starts(with: ["gh", "pr", "view"]), args.contains("autoMergeRequest") {
                return autoMergeOff ? "true\n" : "false\n"
            }
            if args == ["gh", "api", "/repos/acme/tools/pulls/42/commits"] {
                let trailer = lock.withLock { _crowSession }.map { "\\n\\nCrow-Session: \($0.uuidString)" } ?? ""
                return #"[{"sha":"abc1234def5678","commit":{"message":"Add the thing\#(trailer)"}}]"#
            }
            lock.withLock {
                if args.count > 2, args[1] == "pr", args[2] == "ready", args.contains("--undo") { _isDraft = true }
                if args.count > 2, args[1] == "pr", args[2] == "edit" {
                    if let title = args.first(where: { $0.hasPrefix("--title=") }) {
                        _title = String(title.dropFirst("--title=".count))
                    }
                    if let i = args.firstIndex(of: "--add-label"), i + 1 < args.count { _labels.append(args[i + 1]) }
                    if let i = args.firstIndex(of: "--remove-label"), i + 1 < args.count {
                        _labels.removeAll { $0 == args[i + 1] }
                    }
                }
            }
            guard args.count > 2, args[1] == "api", args[2] == "graphql",
                  args.contains(where: { $0.contains("squashMergeAllowed") }) else { return "" }
            return lock.withLock { snapshotJSON() }
        }

        private func snapshotJSON() -> String {
            let labels = _labels.map { #"{"name":"\#($0)"}"# }.joined(separator: ",")
            let reviews = latestReviewStates.enumerated()
                .map {
                    #"{"state":"\#($0.element)","author":{"login":"reviewer\#($0.offset)"},"#
                        + #""commit":{"oid":"abc1234def5678"}}"#
                }
                .joined(separator: ",")
            return """
            {"data":{"repository":{"squashMergeAllowed":true,"autoMergeAllowed":true,"nameWithOwner":"acme/tools",
              "pullRequest":{"number":42,"url":"\(SessionAutonomyEngineTests.prURL)","title":"\(_title)","state":"OPEN",
                "isDraft":\(_isDraft),"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"",
                "headRefName":"feature/x","headRefOid":"abc1234def5678","labels":{"nodes":[\(labels)]},
                "statusCheckRollup":\(checksState.isEmpty ? "null" : #"{"state":"\#(checksState)"}"#),
                "latestReviews":{"nodes":[\(reviews)]},"reviewAuthors":{"nodes":[\(reviews)]},
                "reviewRequests":{"totalCount":0,"nodes":[]}}}}}
            """
        }
    }

    nonisolated static let prURL = "https://github.com/acme/tools/pull/42"
    nonisolated static let ticketURL = "https://github.com/acme/tools/issues/9"

    static func tempStore() -> JSONStore {
        JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-1817-autonomy-\(UUID().uuidString)"))
    }

    struct Harness {
        let tracker: IssueTracker
        let state: AppState
        let session: Session
        let shell: ScriptedGitHub

        @MainActor var setting: StoredMergeSetting? { state.sessions.first?.mergeSetting }
        @MainActor var stored: StoredMergeSetting? { tracker.store.data.sessions.first?.mergeSetting }
        func calls(with argument: String) -> [[String]] { shell.calls.filter { $0.contains(argument) } }
    }

    /// A work session (or another `kind`) with a linked PR, ticketless unless
    /// `ticket`, and stored, as crowd's own are.
    static func harness(
        setting: SessionAutonomy? = nil, ticket: Bool = false, kind: SessionKind = .work,
        workspaces: [WorkspaceInfo] = [], shell: ScriptedGitHub = ScriptedGitHub(),
        autoMergeEnabledAt: Date? = nil
    ) -> Harness {
        let state = AppState()
        let session = Session(
            name: "feature/x", kind: kind, ticketURL: ticket ? ticketURL : nil, provider: .github,
            autoMergeEnabledAt: autoMergeEnabledAt, mergeSetting: setting.map { .chosen($0) })
        state.sessions = [session]
        state.links[session.id] = [SessionLink(sessionID: session.id, label: "PR #42", url: prURL, linkType: .pr)]
        state.prStatus[session.id] = PRStatus()
        let store = tempStore()
        store.mutate { $0.sessions = [session] }
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(shellRunner: shell), store: store)
        let config = AppConfig(workspaces: workspaces)
        tracker.mergeWithoutReviewConfigProvider = { config }
        tracker.autoMergeWatcherEnabledProvider = { true }
        return Harness(tracker: tracker, state: state, session: session, shell: shell)
    }

    /// A PR at head `abc1234`. An approving review, if any, was given on
    /// `approvedOn` (the head unless a test says otherwise).
    static func pr(
        isDraft: Bool = false, labeled: Bool = true, reviewDecision: String = "",
        checksState: String = "SUCCESS", repoAutoMergeAllowed: Bool? = true, latestReviewStates: [String] = [],
        head: String = "abc1234", approvedOn: String? = nil, pendingReviewers: [String] = [],
        changesRequestedBy: [String] = [], otherLabels: [String] = [], reviewsFetched: Bool = true
    ) -> PRRecord {
        let approved = reviewDecision == "APPROVED" || latestReviewStates.contains("APPROVED")
        return PRRecord(
            number: 42, url: prURL, state: "OPEN", mergeable: "MERGEABLE",
            mergeStateStatus: isDraft ? "DRAFT" : "CLEAN", reviewDecision: reviewDecision, isDraft: isDraft,
            headRefName: "feature/x", headRefOid: head, baseRefName: "main", repoNameWithOwner: "acme/tools",
            labels: (labeled ? [LabelInfo(name: "crow:merge", color: "0E8A16")] : [])
                + otherLabels.map { LabelInfo(name: $0) },
            checksState: checksState, latestReviewStates: latestReviewStates,
            approvedCommitOids: approved ? [approvedOn ?? head] : [],
            changesRequestedReviewerLogins: changesRequestedBy, pendingReviewerLogins: pendingReviewers,
            hasPendingReviewRequest: !pendingReviewers.isEmpty, reviewsFetched: reviewsFetched,
            repoAutoMergeAllowed: repoAutoMergeAllowed)
    }

    // MARK: - add-merge-label, and who may change the setting

    @Test func addMergeLabelIsShip() async throws {
        for setting: SessionAutonomy? in [nil, .ask, .hold, .ship] {
            let h = Self.harness(setting: setting)
            _ = try await h.tracker.addMergeLabel(sessionID: h.session.id)
            #expect(h.calls(with: "--add-label").contains { $0.contains("crow:merge") })
            #expect(h.setting?.mode == .ship)
            #expect(h.setting?.source == .set)
            #expect(h.stored == h.setting, "a restart keeps it")
            try await Self.drain(h)
        }
    }

    /// The session's own agent may tighten its setting and never loosen it,
    /// by whichever verb it asks (crow#1977). Anyone else may do either.
    @Test func aSessionMayTightenItsOwnSettingButNotLoosenIt() async throws {
        let order: [SessionAutonomy] = [.ship, .ask, .hold]
        for (i, from) in order.enumerated() {
            for (j, to) in order.enumerated() {
                let h = Self.harness(setting: from)
                let own = h.session.id
                if j < i {
                    await #expect(throws: SessionActionError.self) {
                        _ = try await h.tracker.setMergeSetting(sessionID: own, to: to, caller: own)
                    }
                    #expect(h.setting?.mode == from)
                    #expect(h.shell.writes.isEmpty, "nothing reached GitHub")
                } else {
                    _ = try await h.tracker.setMergeSetting(sessionID: own, to: to, caller: own)
                    #expect(h.setting?.mode == to)
                }
                let other = Self.harness(setting: from)
                _ = try await other.tracker.setMergeSetting(sessionID: other.session.id, to: to, caller: UUID())
                #expect(other.setting?.mode == to)
                try await Self.drain(h)
                try await Self.drain(other)
            }
        }
    }

    @Test func aSessionCantShipItselfWithTheLabelVerbOrByClearing() async throws {
        let asking = Self.harness()  // ticketless: Ask me by default
        do {
            _ = try await asking.tracker.addMergeLabel(sessionID: asking.session.id, caller: asking.session.id)
            Issue.record("the session put crow:merge on its own Ask me PR")
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            #expect(message.contains("Ask me"))
        }
        #expect(asking.shell.writes.isEmpty, "nothing reached GitHub")

        // Clearing a Hold would go back to the default, which is looser.
        let held = Self.harness(setting: .hold)
        await #expect(throws: SessionActionError.self) {
            _ = try await held.tracker.setMergeSetting(sessionID: held.session.id, to: nil, caller: held.session.id)
        }
        #expect(held.setting?.mode == .hold)
    }

    /// crowd starts a PR's clock at that moment, and the PR can merge before
    /// the next poll (`MergeNumbersService`).
    @Test func choosingASettingIsToldOnceItIsStoredAndBeforeGitHubIs() async throws {
        let h = Self.harness(setting: .ask)
        var told: [SessionAutonomy?] = []
        h.tracker.onMergeSettingChosen = {
            told.append(h.setting?.mode)
            #expect(h.shell.writes.isEmpty)
        }
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        #expect(told == [.ship])
    }

    /// A Manager with one linked has a setting: `ManagerOwnsPRTests`.
    @Test func aReviewAndAManagerWithNoPRHaveNoSetting() async {
        for (kind, error) in [
            (SessionKind.manager, SessionActionError.managerHasNoPR("set-autonomy")),
            (.review, .reviewSession("set-autonomy")),
        ] {
            let h = Self.harness(kind: kind)
            if kind == .manager { h.state.links[h.session.id] = [] }
            await #expect(throws: error) {
                _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
            }
            #expect(h.tracker.autonomy(for: h.state.sessions[0]) == nil)
            #expect(h.shell.calls.isEmpty)
        }
    }

    // MARK: - Setting it

    @Test func holdTakesThePROffEveryMergePathAndStopsItsSuite() async throws {
        let h = Self.harness(
            setting: .ship, shell: ScriptedGitHub(labels: ["crow:merge", "ci:full"]), autoMergeEnabledAt: Date())
        h.state.prStatus[h.session.id]?.hasMergeLabel = true
        let warnings = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .hold)
        #expect(warnings.isEmpty)
        #expect(h.shell.labels.isEmpty)
        #expect(h.calls(with: "--disable-auto").count == 1)
        #expect(h.state.prStatus[h.session.id]?.hasMergeLabel == false)
        #expect(h.state.sessions.first?.autoMergeEnabledAt == nil)
        #expect(h.setting?.label == .init(prURL: Self.prURL, present: false))
    }

    /// Ask me leaves `ci:full` alone: a green suite is part of what the
    /// operator is asked about.
    @Test func askMeTakesTheMergeLabelOffAndNothingElse() async throws {
        let h = Self.harness(setting: .ship, shell: ScriptedGitHub(labels: ["crow:merge", "ci:full"]))
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ask)
        #expect(h.shell.labels == ["ci:full"])
        #expect(!h.shell.calls.contains { $0.contains("--disable-auto") }, "Crow never armed it")
    }

    @Test func aPartThatFailsIsAWarningAndTheSettingStands() async throws {
        let h = Self.harness(
            setting: .ship, shell: ScriptedGitHub(labels: ["crow:merge"], failing: ["--remove-label"]))
        let warnings = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .hold)
        #expect(warnings.count == 2)
        #expect(warnings.first?.contains("ci:full") == true)
        #expect(warnings.last?.contains("crow:merge") == true)
        #expect(h.setting?.mode == .hold)
    }

    @Test func aProviderWithoutTheLabelStoresTheSettingAndSaysShipWontMerge() async throws {
        let h = Self.harness()
        h.state.sessions[0].provider = .gitlab
        let held = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .hold)
        #expect(held.isEmpty)
        let shipped = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        #expect(shipped.first?.contains("Crow can't merge") == true)
        #expect(h.shell.writes.isEmpty)
    }

    /// Clearing goes back to the default. crowd's own label mustn't read as a
    /// person's on the next poll, so the default is stored with it.
    @Test func clearingAShipSettingGoesBackToTheDefaultAndStaysThere() async throws {
        let h = Self.harness()
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        try await Self.drain(h)
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: nil)
        #expect(h.setting?.mode == .ask)
        #expect(h.setting?.source == .default)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: true)])
        #expect(h.setting?.mode == .ask, "the poll that began before the label came off changes nothing")
    }

    // MARK: - The label mirrors the setting, and a person changing it

    @Test func theLabelRule() {
        typealias C = AutoMergeController
        let ask = SessionAutonomy.Resolution(mode: .ask, source: .default)
        func sync(
            _ mode: SessionAutonomy?, known: Bool? = nil, labeled: Bool, settling: Bool = false, onPR: String = SessionAutonomyEngineTests.prURL
        ) -> C.LabelSync {
            C.syncLabel(
                stored: mode.map {
                    StoredMergeSetting(mode: $0, source: .set, label: known.map { .init(prURL: onPR, present: $0) })
                },
                start: ask, prURL: Self.prURL, labeled: labeled, settling: settling)
        }
        // Someone added the label: Ship, whatever it was.
        for mode in [SessionAutonomy.ask, .hold] {
            let added = sync(mode, known: false, labeled: true)
            #expect(added.setting.mode == .ship)
            #expect(added.setting.source == .label)
            #expect(added.write == nil)
        }
        // Someone took it off a Ship PR: Ask me, not Hold.
        let removed = sync(.ship, known: true, labeled: false)
        #expect(removed.setting.mode == .ask)
        #expect(removed.setting.source == .label)
        #expect(removed.write == nil)
        // The same label as last time while the setting says otherwise: crowd
        // has one to write.
        #expect(sync(.ship, known: false, labeled: false).write == true)
        #expect(sync(.ask, known: true, labeled: true).write == false)
        #expect(sync(.hold, known: true, labeled: true).write == false)
        // A choice made before crowd saw the PR beats the label it finds.
        #expect(sync(.hold, labeled: true).write == false)
        #expect(sync(.hold, labeled: true).setting.mode == .hold)
        // Another PR's label says nothing about this one.
        #expect(sync(.ship, known: true, labeled: false, onPR: "https://github.com/acme/tools/pull/7").write == true)
        // Nobody chose: the label decides, else the default.
        #expect(sync(nil, labeled: true).setting.source == .label)
        #expect(sync(nil, labeled: true).setting.mode == .ship)
        #expect(sync(nil, labeled: false).setting.mode == .ask)
        #expect(sync(nil, labeled: false).setting.source == .default)
        // Just after crowd's own write, a disagreeing poll began before it.
        for (mode, known) in [(SessionAutonomy.ship, true), (.ask, false)] {
            let late = sync(mode, known: known, labeled: !known, settling: true)
            #expect(late.setting.mode == mode)
            #expect(late.setting.label?.present == known)
            #expect(late.write == nil)
        }
    }

    @Test func addingTheLabelOnGitHubSetsShip() async throws {
        let h = Self.harness()
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        #expect(h.setting?.mode == .ask)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: true)])
        #expect(h.setting?.mode == .ship)
        #expect(h.setting?.source == .label)
        #expect(h.stored == h.setting)
        await Self.settle()
        #expect(h.shell.writes.isEmpty, "the label is already right")
    }

    @Test func removingTheLabelOnGitHubSetsAskMe() async throws {
        let h = Self.harness(ticket: true)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: true)])
        #expect(h.setting?.mode == .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        #expect(h.setting?.mode == .ask)
        #expect(h.setting?.source == .label)
        await Self.settle()
        #expect(h.shell.writes.isEmpty, "crowd doesn't put it back")
    }

    @Test func aShipPRGetsTheLabelOnceAndAnyOtherLosesIt() async throws {
        let h = Self.harness(setting: .ship)
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        try await Self.waitFor { h.calls(with: "--add-label").count == 1 && h.tracker.autoMerge.labelWriting.isEmpty }
        // A poll that read the PR before the write: nothing changes.
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        await Self.settle()
        #expect(h.calls(with: "--add-label").count == 1)
        #expect(h.setting?.mode == .ship)
        // Once that has had time to settle, it was a person.
        let later = Date() + AutoMergeController.labelWriteSettleTime + 1
        h.tracker.mergeIO.now = { later }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        #expect(h.setting?.mode == .ask)

        for setting in [SessionAutonomy.ask, .hold] {
            let other = Self.harness(setting: setting, shell: ScriptedGitHub(labels: ["crow:merge"]))
            other.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: true)])
            try await Self.waitFor { other.shell.labels.isEmpty }
            #expect(other.setting?.mode == setting)
        }
    }

    /// With the watcher on or off: GitHub would merge an armed PR without it.
    @Test(arguments: [true, false])
    func aPRAnEarlierCrowArmedIsDisarmedWhenItIsntShip(watcherOn: Bool) async throws {
        let h = Self.harness(
            setting: .hold, shell: ScriptedGitHub(labels: ["crow:merge"]), autoMergeEnabledAt: Date())
        h.tracker.autoMergeWatcherEnabledProvider = { watcherOn }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: true)])
        try await Self.waitFor { h.state.sessions.first?.autoMergeEnabledAt == nil && h.shell.labels.isEmpty }
        #expect(h.calls(with: "--disable-auto").count == 1)
        try await Self.waitFor { h.tracker.autoMerge.labelWriting.isEmpty }
        let writes = h.shell.writes.count
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        await Self.settle()
        #expect(h.shell.writes.count == writes, "nothing left to do")
    }

    /// Then only every ten minutes: see `MergeSettingInForceTests`.
    @Test func aFailingLabelWriteIsRetriedUpToTheCap() async throws {
        let h = Self.harness(setting: .hold, shell: ScriptedGitHub(labels: ["crow:merge"], failing: ["--remove-label"]))
        let cap = AutoMergeController.maxLabelWriteFailures
        for attempt in 1...cap + 2 {
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: true)])
            try await Self.waitFor {
                h.tracker.autoMerge.labelWriting.isEmpty
                    && h.tracker.autoMerge.labelWriteFailures[Self.prURL]?.count == min(attempt, cap)
            }
            #expect(h.calls(with: "--remove-label").count == min(attempt, cap))
        }
        // Changing the setting starts the count over.
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .ship)
        #expect(h.tracker.autoMerge.labelWriteFailures[Self.prURL] == nil)
        try await Self.drain(h)
    }

    // MARK: - Asking the operator

    @Test func anApprovedAskMePRWaitsOnTheOperator() async throws {
        let h = Self.harness()
        let json = { SessionAutonomyJSON.fields(for: h.state.sessions[0], appState: h.state, config: nil)["merge_ask"] }
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(labeled: false)])
        #expect(h.state.mergeAsks.isEmpty)
        #expect(json() == .null)

        // Approved, its checks still running: Ship is what waits for them.
        let approved = Self.pr(labeled: false, reviewDecision: "APPROVED", checksState: "PENDING")
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [approved])
        let ask = try #require(h.state.mergeAsks[h.session.id])
        #expect(ask.message.contains("PR #42 is approved"))
        #expect(ask.prNumber == 42)
        #expect(json()?.objectValue?["pr_number"] == .int(42))
        await Self.settle()
        #expect(h.shell.writes.isEmpty, "asking merges nothing")

        // The same ask on the next poll, not a new one.
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [approved])
        #expect(h.state.mergeAsks[h.session.id] == ask)

        // Either answer ends it at once.
        _ = try await h.tracker.setMergeSetting(sessionID: h.session.id, to: .hold)
        #expect(h.state.mergeAsks.isEmpty)
        #expect(json() == .null)
    }

    @Test func onlyAskMeAsks() {
        for setting in [SessionAutonomy.ship, .hold] {
            let h = Self.harness(setting: setting)
            h.tracker.autoMergeWatcherEnabledProvider = { false }
            h.tracker.autoMerge.applyAutoMerge(viewerPRs: [
                Self.pr(labeled: setting == .ship, reviewDecision: "APPROVED"),
            ])
            #expect(h.state.mergeAsks.isEmpty)
        }
    }

    @Test func whenAPRIsReadyToAskAbout() {
        let approvedOnly = MergeGateRules(approval: .board)
        let unreviewed = MergeGateRules(approval: .board, mergeWithoutReview: true)
        func asks(_ pr: PRRecord, _ rules: MergeGateRules) -> Bool {
            IssueTracker.mergeAsk(for: MergeGateFacts(pr), rules: rules) != nil
        }
        #expect(asks(Self.pr(reviewDecision: "APPROVED"), approvedOnly))
        #expect(!asks(Self.pr(), approvedOnly))
        #expect(!asks(Self.pr(isDraft: true, reviewDecision: "APPROVED"), approvedOnly))
        #expect(!asks(Self.pr(reviewDecision: "CHANGES_REQUESTED"), approvedOnly))
        // Nobody approves in a repo that merges without review: green is ready.
        #expect(asks(Self.pr(), unreviewed))
        #expect(!asks(Self.pr(checksState: "PENDING"), unreviewed))
    }

    // MARK: - Migration

    @Test func crow1817sModesMoveOnceAndOnlyOnce() throws {
        // As an older build stored them: `send`, a chosen `stop`, and nothing.
        func old(_ mode: String?) throws -> Session {
            var o = try #require(JSONSerialization.jsonObject(
                with: JSONEncoder().encode(Session(name: "s", kind: .work))) as? [String: Any])
            o["mergeSetting"] = nil
            o["autonomy"] = mode
            return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: o))
        }
        let sessions = try [old("send"), old("stop"), old(nil)]
        let store = Self.tempStore()
        store.mutate { $0.sessions = sessions }
        let state = AppState()
        state.sessions = sessions
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(shellRunner: ScriptedGitHub()), store: store)
        #expect(store.data.mergeSettingsMigratedAt == nil)
        var config = AppConfig()
        try ExperimentFlags.startTrial(
            ExperimentSpec(
                key: "session.autonomy", summary: "retired", owner: "x", metric: "none", scope: .perSession,
                issue: 1817),
            now: Date(), in: &config)
        // A config that can't be read says nothing about who had a default
        // mode, so the move waits for a start that can read it.
        tracker.migrateMergeSettings(config: nil)
        #expect(store.data.mergeSettingsMigratedAt == nil)
        tracker.migrateMergeSettings(config: config)
        let modes = { state.sessions.map { tracker.autonomy(for: $0)?.mode } }
        #expect(modes() == [.ship, .hold, .ask])
        #expect(store.data.sessions.map(\.mergeSetting) == state.sessions.map(\.mergeSetting))
        let ranAt = try #require(store.data.mergeSettingsMigratedAt)

        // What an older build reads afterwards: only Ship is `send`.
        let raw = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(store.data)) as? [String: Any])
        let legacy = (raw["sessions"] as? [[String: Any]])?.map { $0["autonomy"] as? String }
        #expect(legacy?.first == "send")
        #expect(legacy?.dropFirst().contains("send") == false)

        // A later start changes nothing, whatever was chosen since.
        state.sessions[0].mergeSetting = .chosen(.hold)
        tracker.migrateMergeSettings(config: config)
        #expect(modes().first == .hold)
        #expect(store.data.mergeSettingsMigratedAt == ranAt)
    }

    // MARK: - The watcher

    @Test func theWatcherMergesNeitherAskMeNorHold() async {
        for setting in [SessionAutonomy.ask, .hold] {
            let h = Self.harness(setting: setting, ticket: true)
            let pr = Self.pr(reviewDecision: "APPROVED")
            let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr])
            #expect(outcome.dispatch == .none)
            #expect(outcome.skip == "#42:\(setting.rawValue)")
            #expect(h.state.autoMergeState[h.session.id] == nil, "the setting is on the row already")
            #expect(!h.tracker.autoMergeInFlight.contains(pr.url))
        }
    }

    /// crow#1977: a ticketed session whose PR carries `crow:merge` is Ship,
    /// as it was before there was a setting. Every Ship PR waits for the
    /// whole gate, so GitHub's own auto-merge is never armed.
    @Test func aLabeledTicketedPRIsShipAndMergesThroughTheGate() async throws {
        let h = Self.harness(ticket: true)
        h.shell.crowSession = h.session.id
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(reviewDecision: "")])
        #expect(h.setting?.mode == .ship)
        #expect(h.state.autoMergeState[h.session.id]?.reason == "merge-gate-hold")
        h.tracker.autoMerge.applyAutoMerge(viewerPRs: [Self.pr(reviewDecision: "APPROVED")])
        try await Self.drain(h)
        #expect(h.calls(with: "--match-head-commit").count == 1)
        #expect(h.calls(with: "--auto").isEmpty)
    }

    @Test func aSettingChangedWhileAMergeStartsStopsIt() async throws {
        let h = Self.harness(setting: .ship)
        h.shell.crowSession = h.session.id
        let pr = Self.pr(reviewDecision: "APPROVED")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr]).dispatch == .directMerge)
        h.state.sessions[0].mergeSetting = .chosen(.hold)
        try await Self.drain(h)
        #expect(h.calls(with: "merge").isEmpty)
        #expect(!h.tracker.autoMergeInFlight.contains(pr.url), "not latched: Ship again merges it")
    }

    @Test func aShipPRIsHeldUntilTheGatePasses() async throws {
        let h = Self.harness(setting: .ship)
        let unreviewed = Self.pr(reviewDecision: "")
        let held = h.tracker.evaluateAutoMerge(session: h.session, byURL: [unreviewed.url: unreviewed])
        #expect(held.dispatch == .none)
        #expect(held.skip == "#42:merge-gate-hold(not-approved)")
        #expect(h.state.autoMergeState[h.session.id]?.reason == "merge-gate-hold")
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("isn't approved") == true)
        #expect(!h.tracker.autoMergeInFlight.contains(unreviewed.url))

        let pending = Self.pr(reviewDecision: "APPROVED", checksState: "PENDING")
        let stillHeld = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pending.url: pending])
        #expect(stillHeld.skip == "#42:merge-gate-hold(checks-not-passing)")

        let approved = Self.pr(reviewDecision: "APPROVED")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
            .dispatch == .directMerge)
        try await Self.drain(h)
    }

    @Test func aShipPRInAMergeWithoutReviewRepoPassesUnreviewed() async throws {
        let h = Self.harness(
            setting: .ship,
            workspaces: [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"])])
        let pr = Self.pr(reviewDecision: "")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [pr.url: pr]).dispatch == .directMerge)
        // An approval of an earlier commit leaves it no worse off than none.
        let stale = Self.pr(reviewDecision: "", latestReviewStates: ["APPROVED"], approvedOn: "0ld0ld0")
        let h2 = Self.harness(
            setting: .ship,
            workspaces: [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"])])
        #expect(h2.tracker.evaluateAutoMerge(session: h2.session, byURL: [stale.url: stale]).dispatch == .directMerge)
        try await Self.drain(h)
        try await Self.drain(h2)
    }

    /// GitHub leaves the review decision empty when branch protection
    /// requires no review, even after an approving review (crow#1817 review).
    /// The hold counts the latest approving review, as Merge PR does.
    @Test func aShipPRApprovedInARepoThatRequiresNoReviewMerges() async throws {
        let h = Self.harness(setting: .ship)
        let approved = Self.pr(reviewDecision: "", latestReviewStates: ["APPROVED"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
            .dispatch == .directMerge)
        // A later change request still holds it.
        let h2 = Self.harness(setting: .ship)
        let objected = Self.pr(reviewDecision: "", latestReviewStates: ["APPROVED", "CHANGES_REQUESTED"])
        let held = h2.tracker.evaluateAutoMerge(session: h2.session, byURL: [objected.url: objected])
        #expect(held.skip == "#42:merge-gate-hold(changes-requested)")
        try await Self.drain(h)
    }

    @Test func aGreenUnreviewedShipPRNamesTheOptIn() {
        let h = Self.harness(setting: .ship, workspaces: [WorkspaceInfo(name: "Acme")])
        let unreviewed = Self.pr(reviewDecision: "")
        _ = h.tracker.evaluateAutoMerge(session: h.session, byURL: [unreviewed.url: unreviewed])
        let message = h.state.autoMergeState[h.session.id]?.message ?? ""
        #expect(message.contains("--merge-without-review-repo acme/tools"))
        // Anything else holding it: no opt-in, it wouldn't merge anyway.
        let h2 = Self.harness(setting: .ship)
        let pending = Self.pr(reviewDecision: "", checksState: "PENDING")
        _ = h2.tracker.evaluateAutoMerge(session: h2.session, byURL: [pending.url: pending])
        #expect(h2.state.autoMergeState[h2.session.id]?.message.contains("merge-without-review") == false)
    }

    // MARK: - The unattended approval and the pinned merge (review round 4)

    /// An approval of an earlier commit doesn't cover the head: a repo that
    /// requires no review, or doesn't dismiss stale approvals, keeps it
    /// through later pushes, and those commits are unreviewed.
    @Test(arguments: ["", "APPROVED"])
    func aShipPRApprovedOnAnEarlierCommitIsHeld(reviewDecision: String) {
        let h = Self.harness(setting: .ship)
        let pushedSince = Self.pr(
            reviewDecision: reviewDecision, latestReviewStates: ["APPROVED"], head: "def5678", approvedOn: "abc1234")
        let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [pushedSince.url: pushedSince])
        #expect(outcome.dispatch == .none)
        #expect(outcome.skip == "#42:merge-gate-hold(approval-stale)")
        #expect(h.state.autoMergeState[h.session.id]?.message.contains("earlier commit") == true)
        #expect(!h.tracker.autoMergeInFlight.contains(pushedSince.url))
    }

    /// GitHub drops a change request from `latestReviews` once its author is
    /// re-requested, so a pending request holds an unattended merge even
    /// beside another reviewer's approval.
    @Test func aShipPRWaitsForAReRequestedReviewer() {
        let h = Self.harness(setting: .ship)
        let reRequested = Self.pr(latestReviewStates: ["APPROVED"], pendingReviewers: ["alice"])
        let outcome = h.tracker.evaluateAutoMerge(session: h.session, byURL: [reRequested.url: reRequested])
        #expect(outcome.skip == "#42:merge-gate-hold(review-request-pending)")
        let visible = Self.pr(
            latestReviewStates: ["APPROVED"], pendingReviewers: ["alice"], changesRequestedBy: ["alice"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [visible.url: visible]).skip
            == "#42:merge-gate-hold(review-request-pending)")
    }

    /// Crow merges the head the gate checked, with `--match-head-commit`, and
    /// never arms GitHub auto-merge.
    @Test func aShipMergeIsPinnedToTheHeadTheGateChecked() async throws {
        let h = Self.harness(setting: .ship)
        h.shell.crowSession = h.session.id
        let approved = Self.pr(latestReviewStates: ["APPROVED"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
            .dispatch == .directMerge)
        try await Self.drain(h)
        let merges = h.shell.calls.filter { $0.starts(with: ["gh", "pr", "merge"]) }
        #expect(merges == [["gh", "pr", "merge", Self.prURL, "--squash", "--delete-branch",
                            "--match-head-commit", "abc1234"]])
        #expect(h.state.sessions.first?.autoMergeEnabledAt != nil)
        #expect(h.state.autoMergeState[h.session.id]?.phase == .merged)
    }

    /// A pinned merge refused because the head or the base moved, or because
    /// GitHub no longer reports the PR mergeable, merged nothing: it never
    /// latches, and each poll runs the gate on what GitHub reports then.
    @Test(arguments: [
        "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)",
        "GraphQL: Base branch was modified. Review and try the merge again. (mergePullRequest)",
        "X Pull request acme/tools#42 is not mergeable: the base branch policy prohibits the merge.",
    ])
    func aShipMergeGitHubRefusedForNowIsCheckedAgain(output: String) async throws {
        let h = Self.harness(
            setting: .ship,
            shell: ScriptedGitHub(failing: ["--match-head-commit"], failureOutput: output))
        h.shell.crowSession = h.session.id
        let approved = Self.pr(latestReviewStates: ["APPROVED"])
        for _ in 0...AutoMergeController.maxMergeFailures {
            #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
                .dispatch == .directMerge)
            try await Self.drain(h)
        }
        #expect(h.state.sessions.first?.autoMergeEnabledAt == nil, "nothing merged")
        #expect(h.tracker.autoMerge.autoMergePermanentSkips.isEmpty)
        #expect(h.tracker.autoMerge.mergeFailureCounts.isEmpty)
        // The next poll sees the pushed head: the approval no longer covers it.
        let moved = Self.pr(latestReviewStates: ["APPROVED"], head: "def5678", approvedOn: "abc1234")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [moved.url: moved]).skip
            == "#42:merge-gate-hold(approval-stale)")
    }

    /// Any other failure may never go away: a few tries on one head, then the
    /// PR says Crow gave up.
    @Test func anUnknownMergeFailureIsTriedThreeTimes() async throws {
        let h = Self.harness(
            setting: .ship,
            shell: ScriptedGitHub(failing: ["--match-head-commit"], failureOutput: "HTTP 403: Resource not accessible"))
        h.shell.crowSession = h.session.id
        let approved = Self.pr(latestReviewStates: ["APPROVED"])
        for attempt in 1...AutoMergeController.maxMergeFailures {
            #expect(h.state.autoMergeState[h.session.id]?.reason != "direct-merge-failed", "before try \(attempt)")
            #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
                .dispatch == .directMerge)
            try await Self.drain(h)
        }
        #expect(h.state.autoMergeState[h.session.id]?.reason == "direct-merge-failed")
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved]).skip?
            .hasSuffix(":direct-merge-failed") == true)
        #expect(h.calls(with: "--match-head-commit").count == AutoMergeController.maxMergeFailures)
    }

    /// An outage or a spent rate limit passes, however long it lasts: tried
    /// again on each poll, never latched (crow#1983).
    @Test(arguments: ["error connecting to api.github.com", "HTTP 502: Bad Gateway", "API rate limit exceeded"])
    func aMergeThatFailsForAPassingReasonIsRetriedNotLatched(output: String) async throws {
        let h = Self.harness(
            setting: .ship, shell: ScriptedGitHub(failing: ["--match-head-commit"], failureOutput: output))
        h.shell.crowSession = h.session.id
        let approved = Self.pr(latestReviewStates: ["APPROVED"])
        for _ in 0..<(AutoMergeController.maxMergeFailures * 2) {
            #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
                .dispatch == .directMerge)
            try await Self.drain(h)
        }
        h.shell.failing = []
        _ = h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
        try await Self.drain(h)
        #expect(h.state.autoMergeState[h.session.id]?.phase == .merged)
    }

    /// In the merge, or in the read of the PR's commits before it.
    @Test(arguments: ["--match-head-commit", "/pulls/42/commits"])
    func aShipMergeRecoversFromABlip(failing: String) async throws {
        let h = Self.harness(
            setting: .ship,
            shell: ScriptedGitHub(failing: [failing], failureOutput: "error connecting to api.github.com"))
        h.shell.crowSession = h.session.id
        let approved = Self.pr(latestReviewStates: ["APPROVED"])
        _ = h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
        try await Self.drain(h)
        h.shell.failing = []
        _ = h.tracker.evaluateAutoMerge(session: h.session, byURL: [approved.url: approved])
        try await Self.drain(h)
        #expect(h.state.autoMergeState[h.session.id]?.phase == .merged)
    }

    // MARK: - mark-wip

    @Test func markWIPMakesADraftAndPrefixesTheTitleOnce() async throws {
        let h = Self.harness()
        let first = try await h.tracker.markWIP(sessionID: h.session.id)
        #expect(first.madeDraft && first.retitled)
        #expect(first.title == "WIP: Add the thing")
        #expect(h.shell.isDraft)
        #expect(h.shell.title == "WIP: Add the thing")
        let writes = h.shell.writes.count

        let second = try await h.tracker.markWIP(sessionID: h.session.id)
        #expect(!second.madeDraft && !second.retitled)
        #expect(second.json["changed"] == .bool(false))
        #expect(h.shell.writes.count == writes, "the second run changes nothing more")
        #expect(h.shell.title == "WIP: Add the thing")
    }

    @Test func markWIPLeavesAWIPTitleAlone() async throws {
        let h = Self.harness(shell: ScriptedGitHub(title: "wip: half done"))
        let result = try await h.tracker.markWIP(sessionID: h.session.id)
        #expect(result.madeDraft && !result.retitled)
        #expect(h.shell.title == "wip: half done")
    }

    // MARK: - crow merge-gate

    @Test func theMergeGateReportsAndWritesNothing() async throws {
        let h = Self.harness(setting: .ship, shell: ScriptedGitHub(labels: ["crow:merge"]))
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(!report.verdict.pass)
        #expect(report.verdict.reasons == [.notApproved])
        #expect(report.json["pass"] == .bool(false))
        #expect(report.json["codes"] == .array([.string("not-approved")]))
        #expect(report.json["autonomy"] == .string("ship"))
        #expect(report.json["session_id"] == .string(h.session.id.uuidString))
        #expect(h.shell.writes.isEmpty)
    }

    /// The report's review half is the unfiltered one crowd's CI queue reads
    /// (crow#1817 review): `no-checks-ran` stays in it beside the top-level
    /// `checks-not-passing`.
    @Test func theMergeGateReviewHalfMatchesTheQueueWhenNoCheckRan() async throws {
        let h = Self.harness(
            setting: .ship,
            workspaces: [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"])],
            shell: ScriptedGitHub(labels: ["crow:merge"], checksState: ""))
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(report.verdict.reasons.contains(.checksNotPassing))
        #expect(!report.verdict.reasons.contains(.noChecksRan), "said once at the top")
        let review = report.json["review"]?.objectValue
        #expect(review?["pass"] == .bool(false))
        #expect(review?["reasons"] == .array([.string(MergeGateReason.noChecksRan.sentence(report.facts))]))
        #expect(MergeGate.reviewReasons(report.facts, rules: report.rules) == [.noChecksRan])
    }

    /// `crow merge-gate` gives the watcher's answer for a Ship PR that
    /// GitHub left with an empty review decision after an approving review
    /// (crow#1817 review round 2): the seed and the cascade point the agent at
    /// the verb.
    @Test func theMergeGateCountsAShipSessionsApprovalAsTheWatcherDoes() async throws {
        let shell = ScriptedGitHub(labels: ["crow:merge"], latestReviewStates: ["APPROVED"])
        let h = Self.harness(setting: .ship, shell: shell)
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(report.verdict.pass)
        #expect(report.rules.approval == .unattended)
        let review = report.json["review"]?.objectValue
        #expect(review?["pass"] == .bool(true))
        #expect(review?["approval"] == .string("unattended"))
        let watched = Self.pr(reviewDecision: "", latestReviewStates: ["APPROVED"])
        #expect(h.tracker.evaluateAutoMerge(session: h.session, byURL: [watched.url: watched])
            .dispatch == .directMerge)
        try await Self.drain(h)

    }

    @Test func theMergeGateNamesTheSetting() async throws {
        let h = Self.harness(shell: ScriptedGitHub(labels: ["crow:merge"]))
        let report = try await h.tracker.mergeGate(prURL: Self.prURL)
        #expect(report.verdict.reasons.first == .askMe)
        #expect(report.json["autonomy"] == .string("ask"))
        #expect(report.json["autonomy_source"] == .string("default"))
        let held = Self.harness(setting: .hold)
        #expect(try await held.tracker.mergeGate(prURL: Self.prURL).verdict.reasons.first == .onHold)
    }

    // MARK: - Rules for Merge PR and the CI queue

    @Test func mergePRAndTheQueueBothFollowTheRepoLists() {
        let lists = [WorkspaceInfo(name: "Acme", mergeWithoutReviewRepos: ["acme/tools"], selfReviewRepos: ["acme/tools"])]
        let h = Self.harness(workspaces: lists)
        for approval in [MergeGateApproval.board, .decision] {
            #expect(h.tracker.mergeGateRules(sessionID: h.session.id, repoSlug: "acme/tools", approval: approval)
                == MergeGateRules(approval: approval, mergeWithoutReview: true, selfReview: true))
        }
        #expect(h.tracker.mergeGateRules(sessionID: h.session.id, repoSlug: "acme/other", approval: .decision)
            == .approvedOnly)
    }

    /// The CI queue asks with `.decision` and Merge PR with `.board`. A Ship
    /// PR gets `.unattended` from the queue, the rule its merge is held on,
    /// and Merge PR keeps `.board`, since a person presses it (crow#1817
    /// review rounds 2 and 4).
    @Test func theQueueCountsAShipPRsApprovalAsTheWatcherDoes() {
        let ship = Self.harness(setting: .ship)
        #expect(ship.tracker.mergeGateRules(sessionID: ship.session.id, repoSlug: "acme/tools", approval: .decision)
            == MergeGateRules(approval: .unattended))
        #expect(ship.tracker.mergeGateRules(sessionID: ship.session.id, repoSlug: "acme/tools", approval: .board)
            == MergeGateRules(approval: .board))
        for setting in [SessionAutonomy.ask, .hold] {
            let h = Self.harness(setting: setting)
            #expect(h.tracker.mergeGateRules(sessionID: h.session.id, repoSlug: "acme/tools", approval: .decision)
                == .approvedOnly)
        }
        #expect(MergeGateApproval.forMode(nil, otherwise: .decision) == .decision)
        #expect(MergeGateApproval.forMode(.hold, otherwise: .board) == .board)
        #expect(MergeGateApproval.forMode(.ship, otherwise: .decision) == .unattended)
        #expect(MergeGateApproval.forMode(.ship, otherwise: .board) == .board)
    }

    // MARK: - Helpers

    /// Wait out the merge attempts a test dispatched. An attempt reads its
    /// tracker after it suspends, so it must not outlive the harness.
    static func drain(_ h: Harness) async throws {
        try await waitFor { h.tracker.autoMerge.attemptsRunning.isEmpty }
    }

    static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    static func waitFor(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("timed out")
    }
}
