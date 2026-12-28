import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// Every round of a PR shares one clone (crow#1921): deleting a finished round
/// keeps the folder while another round has it, and a review whose folder is
/// gone anyway shows as failed.
@Suite("Review clones shared between rounds (crow#1921)", .serialized)
@MainActor
struct ReviewCloneSharingTests {
    private let prURL = "https://github.com/acme/app/pull/9"

    /// A fake `gh`: the viewer is `me`, and every commit's `crow/review` is
    /// `latest`.
    private final class FakeGH: ShellRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[String]] = []
        private var failures: Int
        let latest: String
        init(latest: String = "pending me", failures: Int = 0) {
            self.latest = latest
            self.failures = failures
        }
        struct Down: Error {}
        var calls: [[String]] { lock.withLock { _calls } }
        var posts: [[String]] { calls.filter { $0.contains("POST") } }
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            let fail = lock.withLock {
                _calls.append(args)
                guard failures > 0 else { return false }
                failures -= 1
                return true
            }
            if fail { throw Down() }
            if args.contains("user") { return "me\n" }
            if args.contains("headRefOid") { return String(repeating: "b", count: 40) }
            if args.contains("POST") { return "{}" }
            return latest
        }
    }

    @MainActor
    private struct Fixture {
        let root: URL
        let clone: URL
        let appState = AppState()
        let service: SessionService

        init(gh: FakeGH = FakeGH()) throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-1921-\(UUID().uuidString)")
            clone = root.appendingPathComponent("dev/crow-reviews/app-pr-9")
            service = SessionService(
                store: JSONStore(directory: root.appendingPathComponent("store")), appState: appState,
                providerManager: ProviderManager(shellRunner: gh))
            try makeClone()
        }

        func makeClone() throws {
            try FileManager.default.createDirectory(
                at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)
        }
        var cloneExists: Bool { FileManager.default.fileExists(atPath: clone.path) }
        func cleanUp() { try? FileManager.default.removeItem(at: root) }
        func session(_ id: UUID) -> Session? { appState.sessions.first { $0.id == id } }
    }

    @discardableResult
    private func addRound(
        _ f: Fixture, status: SessionStatus, path: String? = nil, updatedAt: Date = Date()
    ) -> UUID {
        let path = path ?? f.clone.path
        var session = Session(
            name: "review-app-9", kind: .review, updatedAt: updatedAt,
            lastReviewedHeadSha: String(repeating: "a", count: 40))
        session.status = status
        let worktree = SessionWorktree(
            sessionID: session.id, repoName: "app", repoPath: path, worktreePath: path,
            branch: "feature/x", isPrimary: true)
        let link = SessionLink(sessionID: session.id, label: "PR #9", url: prURL, linkType: .pr)
        f.appState.sessions.append(session)
        f.appState.worktrees[session.id] = [worktree]
        f.appState.links[session.id] = [link]
        f.service.store.mutate { data in
            data.sessions.append(session)
            data.worktrees.append(worktree)
            data.links.append(link)
        }
        return session.id
    }

    // MARK: - Deleting a round

    @Test func retentionCleanupKeepsACloneANewerRoundUses() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let old = addRound(f, status: .completed, updatedAt: Date().addingTimeInterval(-7200))
        let new = addRound(f, status: .active)

        let eligible = IssueTracker.sessionsEligibleForCleanup(sessions: f.appState.sessions, retentionHours: 1)
        #expect(eligible == [old])
        for id in eligible { await f.service.deleteSession(id: id) }

        #expect(f.appState.sessions.map(\.id) == [new])
        #expect(f.service.store.data.sessions.map(\.id) == [new])
        #expect(f.cloneExists)
    }

    @Test func theLastRoundRemovesTheClone() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let old = addRound(f, status: .completed)
        let new = addRound(f, status: .completed)
        await f.service.deleteSession(id: old)
        #expect(f.cloneExists)
        await f.service.deleteSession(id: new)
        #expect(!f.cloneExists)
        #expect(f.appState.sessions.isEmpty)
    }

    /// Two rounds deleted at once must not each keep the folder for the other.
    @Test func roundsDeletedTogetherLeaveNoCloneBehind() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let first = addRound(f, status: .completed)
        let second = addRound(f, status: .completed)
        async let a: Void = f.service.deleteSession(id: first)
        async let b: Void = f.service.deleteSession(id: second)
        _ = await (a, b)
        #expect(!f.cloneExists)
        #expect(f.appState.sessions.isEmpty)
    }

    @Test func pathsAreComparedResolved() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let alias = f.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.root.appendingPathComponent("dev"))
        let old = addRound(f, status: .completed)
        let linked = addRound(f, status: .active, path: alias.path + "/crow-reviews/app-pr-9")
        await f.service.deleteSession(id: old)
        #expect(f.cloneExists, "reached through a symlink")

        let again = addRound(f, status: .completed)
        f.appState.worktrees[linked]?[0].worktreePath = f.root.path + "/dev/other/../crow-reviews/app-pr-9"
        try FileManager.default.createDirectory(
            at: f.root.appendingPathComponent("dev/other"), withIntermediateDirectories: true)
        await f.service.deleteSession(id: again)
        #expect(f.cloneExists, "spelled with ..")
    }

    // MARK: - A round that is starting

    @Test func aCloneBeingPreparedIsKept() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let old = addRound(f, status: .completed)
        await f.service.cloneClaims.beginKickoff(path: f.clone.path)
        await f.service.deleteSession(id: old)
        #expect(f.cloneExists)
        #expect(f.session(old) == nil)
        f.service.cloneClaims.endKickoff(path: f.clone.path)
        #expect(!f.service.cloneClaims.isBeingPrepared(path: f.clone.path))
    }

    /// A kickoff that arrives while the folder is being removed waits, then
    /// clones afresh.
    @Test func aKickoffWaitsForARunningRemoval() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let claims = f.service.cloneClaims
        let old = addRound(f, status: .completed)
        #expect(claims.beginRemoval(path: f.clone.path, sessionID: old, appState: f.appState))

        var ready = false
        let kickoff = Task { @MainActor in
            await claims.beginKickoff(path: f.clone.path)
            ready = true
        }
        while !claims.isBeingPrepared(path: f.clone.path) { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        #expect(!ready)
        claims.endRemoval(path: f.clone.path)
        await kickoff.value
        #expect(ready)
        // And from here on the folder is the kickoff's.
        let other = addRound(f, status: .completed)
        #expect(!claims.beginRemoval(path: f.clone.path, sessionID: other, appState: f.appState))
    }

    // MARK: - A review whose clone is gone

    @Test func aReviewWithoutItsCloneFailsAndFreesThePR() async throws {
        let gh = FakeGH()
        let f = try Fixture(gh: gh)
        defer { f.cleanUp() }
        let id = addRound(f, status: .active)
        var told: [(UUID, String?)] = []
        f.service.onReviewFailed = { told.append(($0.id, $1)) }

        #expect(f.service.review.failReviewsWithLostClone().isEmpty, "the clone is there")

        // Emptied, with the leftovers a running agent recreates.
        try FileManager.default.removeItem(at: f.clone)
        try FileManager.default.createDirectory(
            at: f.clone.appendingPathComponent(".claude/.cc-writes"), withIntermediateDirectories: true)
        for task in f.service.review.failReviewsWithLostClone() { await task.value }

        #expect(f.session(id)?.status == .completed)
        #expect(f.session(id)?.reviewFailure == ReviewSessionController.lostCloneReason)
        #expect(f.service.store.data.sessions.first?.reviewFailure == ReviewSessionController.lostCloneReason)
        #expect(f.appState.existingReviewSession(forPRURL: prURL) == nil, "a new round can start")
        #expect(told.map(\.0) == [id] && told.first?.1 == prURL)
        // The reviewed commit and the PR's head, each off `pending`.
        #expect(gh.posts.count == 2)
        #expect(gh.posts.allSatisfy { $0.contains("state=error") && $0.contains("context=crow/review") })

        #expect(f.service.review.failReviewsWithLostClone().isEmpty, "said once")
        f.service.setSessionActive(id: id)
        #expect(f.session(id)?.reviewFailure == nil)
    }

    @Test func clearingTheStatusRetriesAndLeavesANewerRoundAlone() async throws {
        let flaky = FakeGH(failures: 1)
        let f = try Fixture(gh: flaky)
        defer { f.cleanUp() }
        addRound(f, status: .active)
        try FileManager.default.removeItem(at: f.clone)
        for task in f.service.review.failReviewsWithLostClone(retryDelay: .milliseconds(1)) { await task.value }
        #expect(flaky.posts.count == 2)

        let gh = FakeGH()
        let g = try Fixture(gh: gh)
        defer { g.cleanUp() }
        addRound(g, status: .active)
        try FileManager.default.removeItem(at: g.clone)
        let tasks = g.service.review.failReviewsWithLostClone()
        try g.makeClone()
        addRound(g, status: .active)
        for task in tasks { await task.value }
        #expect(gh.calls.isEmpty, "the newer round's pending is real")
    }

    /// An unmounted dev root, a finished round and a clone being prepared are
    /// not lost reviews.
    @Test func onlyAnOpenReviewWithADeletedCloneIsLost() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        try FileManager.default.removeItem(at: f.clone)
        addRound(f, status: .completed)
        addRound(f, status: .active, path: "/Volumes/crow-1921-missing/dev/crow-reviews/app-pr-9")
        #expect(f.service.review.reviewsWithLostClone().isEmpty)
        let open = addRound(f, status: .paused)
        await f.service.cloneClaims.beginKickoff(path: f.clone.path)
        #expect(f.service.review.reviewsWithLostClone().isEmpty)
        f.service.cloneClaims.endKickoff(path: f.clone.path)
        #expect(f.service.review.reviewsWithLostClone().map(\.id) == [open])
    }

    // MARK: - An errored crow/review

    @Test func anErroredStatusStartsANewReviewAndHoldsTheMerge() {
        let pr = PRRecord(
            number: 9, url: prURL, state: "OPEN", mergeable: "MERGEABLE", reviewDecision: "", isDraft: false,
            headRefName: "feature/x", headRefOid: "abc", baseRefName: "main", repoNameWithOwner: "acme/app",
            linkedIssueReferences: [], checksState: "FAILURE", failedCheckNames: [], latestReviewStates: [],
            selfReviewState: .errored)
        let candidates = SelfReviewKickoff.candidates(
            viewerPRs: [pr], workSessionPRURLs: [prURL], selfReviews: { _ in true })
        #expect(candidates.map(\.url) == [prURL])
        #expect(PRStatusController.buildPRStatus(from: pr).checksPass == .unknown, "no failing CI to fix")
        #expect(MergeGate.reviewReasons(
            MergeGateFacts(pr), rules: MergeGateRules(approval: .unattended, mergeWithoutReview: true, selfReview: true))
            .contains(.selfReviewMissing))
    }
}
