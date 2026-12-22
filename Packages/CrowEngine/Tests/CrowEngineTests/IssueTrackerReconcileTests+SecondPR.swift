import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// Second PRs (crow#1833): an open PR a live work session opened but no
/// session holds as its `pr` link is offered to that session as a child.
/// Each trigger, then every case that must not offer.
@Suite("IssueTracker reconcile: second-PR offers (crow#1833)")
struct IssueTrackerReconcileSecondPRTests {
    static let own = "https://github.com/acme/app/pull/10"
    static let infra = "https://github.com/acme/infra/pull/42"

    static func openPR(
        _ url: String = infra, branch: String = "feature/infra", state: String = "OPEN", fork: Bool = false
    ) -> SecondPROffers.OpenPR {
        let parsed = PRLinkReconciler.parseGitHubPRURL(url)!
        return SecondPROffers.OpenPR(
            url: url, number: parsed.number, repo: parsed.slug, branch: branch, state: state,
            isCrossRepository: fork)
    }

    static func link(_ session: Session, _ url: String, _ type: LinkType, secondary: Bool = false) -> SessionLink {
        var link = SessionLink(sessionID: session.id, label: "PR", url: url, linkType: type)
        if secondary { link.role = .secondary }
        return link
    }

    static func worktree(
        _ session: Session, repo: String, branch: String, primary: Bool
    ) -> SessionWorktree {
        SessionWorktree(
            sessionID: session.id, repoName: repo, repoPath: "/dev/\(repo)", worktreePath: "/dev/ws/\(repo)-wt",
            branch: branch, isPrimary: primary)
    }

    /// The parent: a work session whose own PR is `own`, in acme/app.
    static func parent(_ extra: (inout Session) -> Void = { _ in }) -> Session {
        var s = Session(name: "app-work", kind: .work)
        extra(&s)
        return s
    }

    static func detect(
        _ sessions: [Session], links: [SessionLink] = [], worktrees: [SessionWorktree] = [],
        prs: [SecondPROffers.OpenPR] = [openPR()], previous: [UUID: [SessionPROffer]] = [:],
        now: Date = Date(timeIntervalSince1970: 1_000), slugs: inout [String]
    ) -> [UUID: [SessionPROffer]] {
        SecondPROffers.detect(
            sessions: sessions, links: Dictionary(grouping: links, by: \.sessionID),
            worktrees: Dictionary(grouping: worktrees, by: \.sessionID), openPRs: prs, previous: previous, now: now
        ) { wt in
            slugs.append(wt.repoName)
            return wt.repoName
        }
    }

    static func detect(
        _ sessions: [Session], links: [SessionLink] = [], worktrees: [SessionWorktree] = [],
        prs: [SecondPROffers.OpenPR] = [openPR()], previous: [UUID: [SessionPROffer]] = [:],
        now: Date = Date(timeIntervalSince1970: 1_000)
    ) -> [UUID: [SessionPROffer]] {
        var slugs: [String] = []
        return detect(sessions, links: links, worktrees: worktrees, prs: prs, previous: previous, now: now, slugs: &slugs)
    }

    // MARK: Triggers

    @Test func aPrimaryCustomLinkToTheOpenPRIsOffered() throws {
        let s = Self.parent()
        let offers = Self.detect([s], links: [Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom)])
        let offer = try #require(offers[s.id]?.first)
        #expect(offers[s.id]?.count == 1)
        #expect(offer.url == Self.infra)
        #expect(offer.number == 42)
        #expect(offer.repo == "acme/infra")
        #expect(offer.branch == "feature/infra")
        #expect(offer.reasons == [.customLink])
        #expect(offer.headline == "PR #42 in acme/infra isn't watched. Give it its own session?")
    }

    @Test func aCustomLinkInAnotherSpellingStillMatches() {
        let s = Self.parent()
        let spelled = "https://GitHub.com/ACME/Infra/pull/42/files"
        let offers = Self.detect([s], links: [Self.link(s, Self.own, .pr), Self.link(s, spelled, .custom)])
        #expect(offers[s.id]?.map(\.reasons) == [[.customLink]])
    }

    @Test func itsBranchInANonPrimaryWorktreeOfThePRsRepoIsOffered() {
        let s = Self.parent()
        var slugs: [String] = []
        let offers = Self.detect(
            [s], links: [Self.link(s, Self.own, .pr)],
            worktrees: [
                Self.worktree(s, repo: "acme/app", branch: "feature/app", primary: true),
                Self.worktree(s, repo: "acme/infra", branch: "feature/infra", primary: false),
                Self.worktree(s, repo: "acme/docs", branch: "main", primary: false),
            ],
            slugs: &slugs)
        #expect(offers[s.id]?.map(\.reasons) == [[.worktree]])
        #expect(slugs == ["acme/infra"], "a remote is read only for a worktree on an open PR's branch")
    }

    @Test func anAddLinkSkipOfItsURLIsOffered() {
        let s = Self.parent { $0.prLinkSkips = [Self.infra] }
        let offers = Self.detect([s], links: [Self.link(s, Self.own, .pr)])
        #expect(offers[s.id]?.map(\.reasons) == [[.addLinkSkip]])
    }

    @Test func everyReasonThatHoldsIsListed() {
        let s = Self.parent { $0.prLinkSkips = [Self.infra] }
        let offers = Self.detect(
            [s], links: [Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom)],
            worktrees: [
                Self.worktree(s, repo: "acme/app", branch: "feature/app", primary: true),
                Self.worktree(s, repo: "acme/infra", branch: "feature/infra", primary: false),
            ])
        #expect(offers[s.id]?.map(\.reasons) == [[.customLink, .worktree, .addLinkSkip]])
    }

    @Test func aSessionWithNoPRYetIsOfferedItsCustomLinkedPR() {
        let s = Self.parent()
        #expect(Self.detect([s], links: [Self.link(s, Self.infra, .custom)])[s.id]?.count == 1)
    }

    @Test func anOfferKeepsWhenItWasFirstMade() {
        let s = Self.parent()
        let links = [Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom)]
        let first = Self.detect([s], links: links, now: Date(timeIntervalSince1970: 1_000))
        let second = Self.detect([s], links: links, previous: first, now: Date(timeIntervalSince1970: 5_000))
        #expect(second[s.id]?.first?.since == Date(timeIntervalSince1970: 1_000))
        #expect(SecondPROffers.added(second, since: first).isEmpty)
        #expect(SecondPROffers.added(first, since: [:]).map(\.url) == [Self.infra])
    }

    // MARK: Never offered

    @Test func aCapturedSecondaryLinkAloneIsNotOffered() {
        let s = Self.parent()
        let offers = Self.detect([s], links: [
            Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom, secondary: true),
        ])
        #expect(offers.isEmpty)
    }

    @Test func aForkPRIsNotOffered() {
        let s = Self.parent { $0.prLinkSkips = [Self.infra] }
        let offers = Self.detect(
            [s], links: [Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom)],
            prs: [Self.openPR(fork: true)])
        #expect(offers.isEmpty)
    }

    @Test func aPRAnotherLiveSessionHoldsIsNotOffered() {
        let s = Self.parent()
        let child = Session(name: "infra-child", kind: .work)
        let offers = Self.detect(
            [s, child],
            links: [Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom), Self.link(child, Self.infra, .pr)])
        #expect(offers.isEmpty)
    }

    @Test func aPROnlyACompletedSessionHoldsIsStillOffered() {
        let s = Self.parent()
        let done = Session(name: "done", status: .completed, kind: .work)
        let offers = Self.detect(
            [s, done],
            links: [Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom), Self.link(done, Self.infra, .pr)])
        #expect(offers[s.id]?.count == 1)
    }

    @Test func aDismissedPRIsNotOfferedAgain() {
        let s = Self.parent { $0.prOfferDismissals = [SecondPROffers.key(Self.infra)!] }
        let offers = Self.detect([s], links: [Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom)])
        #expect(offers.isEmpty)
    }

    @Test func theSessionsOwnPRIsNotOffered() {
        let s = Self.parent { $0.prLinkSkips = [Self.own] }
        let offers = Self.detect(
            [s], links: [Self.link(s, Self.own, .pr), Self.link(s, Self.own, .custom)],
            worktrees: [Self.worktree(s, repo: "acme/app", branch: "feature/app", primary: true)],
            prs: [Self.openPR(Self.own, branch: "feature/app")])
        #expect(offers.isEmpty)
    }

    @Test func thePrimaryWorktreesBranchIsNotATrigger() {
        // The primary's branch is the session's own PR, which the PR-link
        // pass links to it by that branch.
        let s = Self.parent()
        let offers = Self.detect(
            [s], worktrees: [Self.worktree(s, repo: "acme/infra", branch: "feature/infra", primary: true)])
        #expect(offers.isEmpty)
    }

    @Test func theSameBranchNameInAnotherRepoIsNotATrigger() {
        let s = Self.parent()
        let offers = Self.detect(
            [s], links: [Self.link(s, Self.own, .pr)],
            worktrees: [
                Self.worktree(s, repo: "acme/app", branch: "feature/app", primary: true),
                Self.worktree(s, repo: "acme/docs", branch: "feature/infra", primary: false),
            ])
        #expect(offers.isEmpty)
    }

    @Test func aClosedOrMergedPRIsNotOffered() {
        let s = Self.parent()
        for state in ["CLOSED", "MERGED"] {
            let offers = Self.detect(
                [s], links: [Self.link(s, Self.own, .pr), Self.link(s, Self.infra, .custom)],
                prs: [Self.openPR(state: state)])
            #expect(offers.isEmpty, "\(state)")
        }
    }

    @Test func onlyLiveWorkSessionsAreOffered() {
        let links: (Session) -> [SessionLink] = { [Self.link($0, Self.infra, .custom)] }
        for session in [
            Session(name: "done", status: .completed, kind: .work),
            Session(name: "gone", status: .archived, kind: .work),
            Session(name: "review", kind: .review),
            Session(name: "manager", kind: .manager),
        ] {
            #expect(Self.detect([session], links: links(session)).isEmpty, "\(session.name)")
        }
    }
}

/// The pass on a poll: the trial flag, `appState.prOffers`, and auto-adopt.
@Suite("IssueTracker second-PR pass (crow#1833)")
@MainActor
struct IssueTrackerSecondPRPassTests {
    private static func tempStore() -> JSONStore {
        JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-second-pr-\(UUID().uuidString)"))
    }

    private static func fetch(_ prs: [PRRecord]) -> BoardPoller.BoardPollFetch {
        BoardPoller.BoardPollFetch(
            issues: [], doneCount: 0,
            ghResult: BoardPoller.ConsolidatedGitHubResponse(
                openIssues: [], closedIssues: [], closedTotalCount: 0,
                viewerPRs: prs, reviewRequests: [], reviewedPRs: [],
                viewerLogin: "me", rateLimit: nil),
            githubEvents: [],
            staleFetch: .init(prs: [], complete: true))
    }

    private static func record(_ url: String, branch: String, fork: Bool = false) -> PRRecord {
        let parsed = PRLinkReconciler.parseGitHubPRURL(url)!
        return PRRecord(
            number: parsed.number, url: url, state: "OPEN", headRefName: branch, repoNameWithOwner: parsed.slug,
            isCrossRepository: fork)
    }

    private static func config(on: Bool, autoAdopt: Bool = false) -> AppConfig {
        var config = AppConfig()
        if on { try! ExperimentFlags.startTrial(.threadsChildren, now: Date(), in: &config) }
        config.threads.children.autoAdopt = autoAdopt
        return config
    }

    /// A parent whose own PR is on its primary worktree's branch, with a
    /// second worktree (another repo) on the infra PR's branch. Worktree
    /// paths aren't git repos, so the slug comes from `repoName`.
    private static func harness() -> (IssueTracker, AppState, Session) {
        let state = AppState()
        let s = Session(name: "app-work", kind: .work)
        state.sessions = [s]
        state.links[s.id] = [SessionLink(
            sessionID: s.id, label: "PR #10", url: IssueTrackerReconcileSecondPRTests.own, linkType: .pr)]
        state.worktrees[s.id] = [
            IssueTrackerReconcileSecondPRTests.worktree(s, repo: "acme/app", branch: "feature/app", primary: true),
            IssueTrackerReconcileSecondPRTests.worktree(s, repo: "acme/infra", branch: "feature/infra", primary: false),
        ]
        let tracker = IssueTracker(appState: state, providerManager: ProviderManager(), store: tempStore())
        return (tracker, state, s)
    }

    private static let prs = [
        record(IssueTrackerReconcileSecondPRTests.own, branch: "feature/app"),
        record(IssueTrackerReconcileSecondPRTests.infra, branch: "feature/infra"),
    ]

    @Test func withTheTrialOffNothingIsOffered() {
        let (tracker, state, _) = Self.harness()
        var adopted: [[SessionPROffer]] = []
        tracker.onAutoAdoptSecondPRs = { adopted.append($0) }
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: false, autoAdopt: true))
        #expect(state.prOffers.isEmpty)
        #expect(adopted.isEmpty)
    }

    @Test func withTheTrialOnTheSecondPRIsOfferedOnThePoll() {
        let (tracker, state, s) = Self.harness()
        var adopted: [[SessionPROffer]] = []
        tracker.onAutoAdoptSecondPRs = { adopted.append($0) }
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true))
        #expect(state.prOffers[s.id]?.map(\.url) == [IssueTrackerReconcileSecondPRTests.infra])
        #expect(state.prOffers[s.id]?.first?.reasons == [.worktree])
        #expect(adopted.isEmpty, "offered, not adopted, while autoAdopt is off")
        // Its links are untouched: the offer is not a link.
        #expect(state.links(for: s.id).map(\.url) == [IssueTrackerReconcileSecondPRTests.own])
    }

    @Test func turningTheTrialOffDropsTheOffers() {
        let (tracker, state, _) = Self.harness()
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true))
        #expect(!state.prOffers.isEmpty)
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: false))
        #expect(state.prOffers.isEmpty)
    }

    /// A poll reads its config, then fetches; `crow flag off
    /// threads.children` lands during the fetch and drops the offers. The
    /// apply takes the flags as they are then, so it doesn't bring them back.
    @Test func aTrialTurnedOffDuringTheFetchStaysOff() {
        let (tracker, state, _) = Self.harness()
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true))
        let polled = Self.config(on: true)
        let now = Self.config(on: false)
        SecondPROffers.dropUnlessTrialOn(now, appState: state)
        #expect(state.prOffers.isEmpty)
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: IssueTracker.withCurrentFlags(polled, current: now))
        #expect(state.prOffers.isEmpty)
        // An unreadable config keeps the poll's own copy.
        #expect(IssueTracker.withCurrentFlags(polled, current: nil) == polled)
    }

    @Test func onceAChildHoldsThePRTheOfferGoes() {
        let (tracker, state, _) = Self.harness()
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true))
        let child = Session(name: "infra-child", kind: .work)
        state.sessions.append(child)
        state.links[child.id] = [SessionLink(
            sessionID: child.id, label: "PR #42", url: IssueTrackerReconcileSecondPRTests.infra, linkType: .pr)]
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true))
        #expect(state.prOffers.isEmpty)
    }

    @Test func autoAdoptHandsEachOfferOverOnce() {
        let (tracker, state, s) = Self.harness()
        var adopted: [[SessionPROffer]] = []
        tracker.onAutoAdoptSecondPRs = { adopted.append($0) }
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: true))
        #expect(adopted.map { $0.map(\.url) } == [[IssueTrackerReconcileSecondPRTests.infra]])
        #expect(adopted.first?.first?.sessionID == s.id)
        // Still offered (the spawn hasn't landed): not handed over again.
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: true))
        #expect(adopted.count == 1)
        #expect(state.prOffers[s.id]?.count == 1)
    }

    @Test func withdrawDropsAnOfferAtOnce() {
        let (tracker, state, s) = Self.harness()
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true))
        let key = SecondPROffers.key("https://github.com/ACME/infra/pull/42/files")!
        #expect(SecondPROffers.withdraw(key: key, sessionID: UUID(), appState: state) == 0)
        #expect(SecondPROffers.withdraw(key: key, sessionID: s.id, appState: state) == 1)
        #expect(state.prOffers.isEmpty)
    }

    @Test func anOfferIsStillOfferedUntilDismissedOrWithdrawn() throws {
        let (tracker, state, s) = Self.harness()
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true))
        let offer = try #require(state.prOffers[s.id]?.first)
        #expect(SecondPROffers.isStillOffered(offer, appState: state))
        // A dismissal the offer list hasn't caught up with yet still counts.
        let key = try #require(SecondPROffers.key(offer.url))
        state.sessions[0].prOfferDismissals = [key]
        #expect(!SecondPROffers.isStillOffered(offer, appState: state))
        state.sessions[0].prOfferDismissals = []
        SecondPROffers.withdraw(key: key, appState: state)
        #expect(!SecondPROffers.isStillOffered(offer, appState: state))
    }

    @Test func theTakeoverNoticeIsOneLineNamingTheWorktreeAndTheChild() {
        let notice = SecondPROffers.takeoverNotice(
            childName: "infra-pr-42", prURL: IssueTrackerReconcileSecondPRTests.infra,
            worktreePath: "/dev/Corveil/infra-side", branch: "feature/infra")
        #expect(notice.hasSuffix("\n"))
        #expect(notice.dropLast().contains("\n") == false)
        #expect(notice.contains("infra-pr-42"))
        #expect(notice.contains("/dev/Corveil/infra-side"))
        #expect(notice.contains("`feature/infra`"))
        #expect(notice.contains("Stop working there"))
        #expect(notice.contains(IssueTrackerReconcileSecondPRTests.infra))
    }

    /// A session's first PR is never handed to auto-adopt: until the session
    /// holds a PR of its own, the one it opened may be that PR, waiting on
    /// its `add-link --type pr`. Once it holds one, the next poll hands over.
    @Test func autoAdoptSkipsASessionWithNoPRUntilItHasOne() throws {
        let (tracker, state, s) = Self.harness()
        let ownLink = try #require(state.links[s.id]?.first)
        state.links[s.id] = []
        var adopted: [[SessionPROffer]] = []
        tracker.onAutoAdoptSecondPRs = { adopted.append($0) }
        // Its first PR comes from the infra worktree, before its own app PR
        // exists: offered, never handed over.
        let infraOnly = [Self.record(IssueTrackerReconcileSecondPRTests.infra, branch: "feature/infra")]
        tracker.applyFetchedBoard(Self.fetch(infraOnly), config: Self.config(on: true, autoAdopt: true))
        #expect(state.prOffers[s.id]?.map(\.url) == [IssueTrackerReconcileSecondPRTests.infra])
        #expect(adopted.isEmpty)
        // It links its own PR: the infra PR is a second PR now.
        state.links[s.id] = [ownLink]
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: true))
        #expect(adopted.map { $0.map(\.url) } == [[IssueTrackerReconcileSecondPRTests.infra]])
    }

    @Test func retryAutoAdoptHandsAnOfferOverAgain() throws {
        let (tracker, state, s) = Self.harness()
        var adopted: [[SessionPROffer]] = []
        tracker.onAutoAdoptSecondPRs = { adopted.append($0) }
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: true))
        let offer = try #require(adopted.first?.first)
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: true))
        #expect(adopted.count == 1)
        tracker.retryAutoAdopt(offer)
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: true))
        #expect(adopted.count == 2)
        #expect(state.prOffers[s.id]?.count == 1)
    }

    /// autoAdopt is switched off after a poll handed an offer over but before
    /// its turn: the adopter skips it and hands it back. Polls while the
    /// setting is off hand nothing over; switched on again, the offer goes.
    @Test func anOfferSkippedWhileAutoAdoptWasOffIsHandedOverOnceItIsOn() throws {
        let (tracker, _, _) = Self.harness()
        var adopted: [[SessionPROffer]] = []
        tracker.onAutoAdoptSecondPRs = { adopted.append($0) }
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: true))
        let offer = try #require(adopted.first?.first)
        tracker.retryAutoAdopt(offer)
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: false))
        #expect(adopted.count == 1)
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true, autoAdopt: true))
        #expect(adopted.map { $0.map(\.url) } == [
            [IssueTrackerReconcileSecondPRTests.infra], [IssueTrackerReconcileSecondPRTests.infra],
        ])
    }

    /// `spawn-child` refuses a branch in the parent's primary worktree, so
    /// auto-adopt asks git where it is: the branch and the repo must match,
    /// since a session's worktrees in other repos often share a branch name.
    @Test(arguments: [
        ("feature/infra", "git@github.com:acme/infra.git", true),
        ("feature/infra", "https://github.com/ACME/Infra.git", true),
        ("feature/infra", "git@github.com:acme/app.git", false),
        ("feature/app", "git@github.com:acme/infra.git", false),
    ])
    func aBranchCheckedOutInThePrimaryWorktreeIsSeenOnlyInItsOwnRepo(
        head: String, origin: String, expected: Bool
    ) async throws {
        let (tracker, state, s) = Self.harness()
        tracker.applyFetchedBoard(Self.fetch(Self.prs), config: Self.config(on: true))
        let offer = try #require(state.prOffers[s.id]?.first)
        let primaryRow = state.worktrees[s.id]?.first { $0.isPrimary }
        let primary = try #require(primaryRow)
        let seen = await SecondPROffers.isCheckedOutInPrimary(offer, primary: primary) { args, _ in
            args.first == "rev-parse" ? .success(head + "\n") : .success(origin + "\n")
        }
        #expect(seen == expected)
        let unreadable = await SecondPROffers.isCheckedOutInPrimary(offer, primary: primary) { _, _ in
            .failure(StartWorkIOError("not a git repo"))
        }
        #expect(!unreadable)
    }
}
