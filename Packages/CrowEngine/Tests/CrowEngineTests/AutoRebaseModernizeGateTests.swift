import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1811, end to end: `attemptRebase` against real git (a bare `origin`
/// and a clone as the session's worktree), with `gh` faked so the PR's commits
/// carry this session's `Crow-Session` trailer. Commit dates are pinned
/// relative to the real clock, because the gate compares them with `Date()`.
///
/// A PR whose base moved on without it more than `modernizeAfterDays` ago is
/// handed to `/crow-modernize` once and neither rebased, merged nor updated
/// through the host. With the setting at 0, or a base that moved recently,
/// it is rebased and pushed as before. Needs `git` on PATH.
///
/// The test's own git calls block on `waitUntilExit`, so they run off the
/// main actor (`offMain`). Run on it, they stall every other suite's
/// MainActor hop for seconds and fail their latency bounds.
@Suite("Auto-rebase modernize gate, real git (crow#1811)", .serialized)
@MainActor
struct AutoRebaseModernizeGateTests {
    nonisolated private static let day: TimeInterval = 86_400
    private static let prURL = "https://github.com/corveil/crow/pull/1811"

    // MARK: - git

    /// Run blocking work on a background thread, not the main actor.
    nonisolated private static func offMain<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await Task.detached { body() }.value
    }

    @discardableResult
    nonisolated private static func git(_ args: [String], in dir: String? = nil, date: Date? = nil) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var full = ["git"]
        if let dir { full += ["-C", dir] }
        full += args
        p.arguments = full
        var env = ProcessInfo.processInfo.environment
        env["GIT_AUTHOR_NAME"] = "Test"; env["GIT_AUTHOR_EMAIL"] = "test@example.com"
        env["GIT_COMMITTER_NAME"] = "Test"; env["GIT_COMMITTER_EMAIL"] = "test@example.com"
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"; env["GIT_CONFIG_SYSTEM"] = "/dev/null"
        if let date {
            let stamp = "@\(Int(date.timeIntervalSince1970)) +0000"
            env["GIT_AUTHOR_DATE"] = stamp
            env["GIT_COMMITTER_DATE"] = stamp
        }
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try? p.run()
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    nonisolated private static func sha(_ ref: String, in dir: String) -> String {
        git(["rev-parse", ref], in: dir).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func commit(_ name: String, in work: String, at date: Date) {
        try? "\(name)\n".write(
            toFile: (work as NSString).appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
        git(["add", "."], in: work)
        git(["commit", "-m", name], in: work, date: date)
    }

    /// `origin` (bare) and `work`, a clone on `feature`: `main` has one commit
    /// 40 days old, `feature` one commit on top of it 39 days old, and then
    /// `main` moves on at `mainMovedAt`. `work` has fetched it, as the session's
    /// worktree would have, and is clean. With `fork`, `feature` is pushed to a
    /// second bare repo instead, as a fork PR's head is (#1590).
    private struct Repo: Sendable {
        let root: String
        let origin: String
        let work: String
        let fork: String?

        /// `feature` on the fork.
        func forkFeature() async -> String {
            guard let fork else { return "" }
            return await AutoRebaseModernizeGateTests.offMain {
                AutoRebaseModernizeGateTests.sha("feature", in: fork)
            }
        }

        /// `feature` on `origin`: what the PR's head is.
        func originFeature() async -> String {
            let origin = origin
            return await AutoRebaseModernizeGateTests.offMain {
                AutoRebaseModernizeGateTests.sha("feature", in: origin)
            }
        }

        func head() async -> String {
            let work = work
            return await AutoRebaseModernizeGateTests.offMain { AutoRebaseModernizeGateTests.sha("HEAD", in: work) }
        }

        func git(_ args: [String]) async -> Int32 {
            let work = work
            return await AutoRebaseModernizeGateTests.offMain { AutoRebaseModernizeGateTests.git(args, in: work).code }
        }
    }

    private static func repo(mainMovedAt: Date, now: Date, fork: Bool = false) async -> Repo? {
        guard await offMain({ git(["--version"]).code == 0 }) else { return nil }
        return await offMain { makeRepo(now: now, mainMovedAt: mainMovedAt, fork: fork) }
    }

    nonisolated private static func makeRepo(now: Date, mainMovedAt: Date, fork useFork: Bool) -> Repo? {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("crow-1811-gate-\(UUID().uuidString)")
        let origin = (root as NSString).appendingPathComponent("origin.git")
        let fork = (root as NSString).appendingPathComponent("fork.git")
        let work = (root as NSString).appendingPathComponent("work")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        guard git(["init", "--bare", "-b", "main", origin]).code == 0,
              git(["clone", origin, work]).code == 0 else { return nil }
        if useFork, git(["init", "--bare", "-b", "main", fork]).code != 0 { return nil }
        // `GitManager` runs git with the real environment: give the clone its
        // own identity so the rebase can commit.
        git(["config", "user.name", "Test"], in: work)
        git(["config", "user.email", "test@example.com"], in: work)
        git(["config", "commit.gpgsign", "false"], in: work)
        commit("base", in: work, at: now - 40 * day)
        guard git(["push", "-u", "origin", "main"], in: work).code == 0 else { return nil }
        git(["switch", "-c", "feature"], in: work)
        commit("feature", in: work, at: now - 39 * day)
        // A fork's head is pushed by path: the worktree's only remote is origin.
        guard git(useFork ? ["push", fork, "feature"] : ["push", "-u", "origin", "feature"], in: work).code == 0
        else { return nil }
        git(["switch", "main"], in: work)
        commit("main-moved", in: work, at: mainMovedAt)
        guard git(["push", "origin", "main"], in: work).code == 0 else { return nil }
        git(["switch", "feature"], in: work)
        git(["fetch", "origin"], in: work)
        return Repo(root: root, origin: origin, work: work, fork: useFork ? fork : nil)
    }

    // MARK: - gh

    /// Answers the Crow-authorship check with one commit carrying the
    /// session's trailer, and records every call so a test can show nothing
    /// asked the host to update the branch.
    private final class FakeGH: ShellRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        let sessionID: UUID

        init(sessionID: UUID) { self.sessionID = sessionID }

        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            lock.withLock { recorded.append(args) }
            if args.contains(where: { $0.hasSuffix("/pulls/1811/commits") }) {
                let message = "feature\\n\\nCrow-Session: \(sessionID.uuidString)"
                return #"[{"sha":"abc","commit":{"message":""# + message + #""}}]"#
            }
            return ""
        }

        var calls: [[String]] { lock.withLock { recorded } }
    }

    // MARK: - Harness

    @MainActor
    private final class Harness {
        let state = AppState()
        let store: JSONStore
        let tracker: IssueTracker
        let session: Session
        let gh: FakeGH
        let repo: Repo
        var modernizeAfterDays: Int
        var requests: [AutoRebaseModernizeRequest] = []
        var pushed = 0
        var conflicts = 0

        init(repo: Repo, modernizeAfterDays: Int, strategy: PRUpdateStrategy) {
            self.repo = repo
            self.modernizeAfterDays = modernizeAfterDays
            let session = Session(name: "feature", kind: .work, provider: .github)
            self.session = session
            gh = FakeGH(sessionID: session.id)
            let link = SessionLink(sessionID: session.id, label: "PR #1811",
                                   url: AutoRebaseModernizeGateTests.prURL, linkType: .pr)
            state.sessions = [session]
            state.links[session.id] = [link]
            state.worktrees[session.id] = [SessionWorktree(
                sessionID: session.id, repoName: "crow",
                repoPath: (repo.root as NSString).appendingPathComponent("main-checkout"),
                worktreePath: repo.work, branch: "feature", isPrimary: true)]
            store = JSONStore(directory: URL(fileURLWithPath: repo.root).appendingPathComponent("store"))
            store.mutate { data in
                data.sessions = [session]
                data.links = [link]
            }
            tracker = IssueTracker(appState: state, providerManager: ProviderManager(shellRunner: gh), store: store)
            tracker.autoMergeWatcherEnabledProvider = { false }
            tracker.autoRebaseAndResolveConflictsProvider = { true }
            tracker.prUpdateStrategyProvider = { _ in strategy }
            tracker.modernizeAfterDaysProvider = { [unowned self] in self.modernizeAfterDays }
            tracker.onAutoRebaseModernize = { [unowned self] in
                self.requests.append($0)
                return .sent
            }
            tracker.onAutoRebasePushed = { [unowned self] _, _, _, _ in self.pushed += 1 }
            tracker.onAutoRebaseConflicts = { [unowned self] _, _, _ in self.conflicts += 1 }
        }

        func pr(head: String) -> PRRecord {
            PRRecord(
                number: 1811, url: AutoRebaseModernizeGateTests.prURL, state: "OPEN",
                mergeable: "MERGEABLE", mergeStateStatus: "BEHIND",
                reviewDecision: "", isDraft: false,
                headRefName: "feature", headRefOid: head, baseRefName: "main",
                repoNameWithOwner: "corveil/crow", labels: [],
                isCrossRepository: repo.fork != nil,
                headRepoNameWithOwner: repo.fork != nil ? "contributor/crow" : "",
                headRepoURL: repo.fork ?? "")
        }

        /// One watcher pass over the PR at `head`, waited out.
        func poll(head: String) async throws {
            tracker.autoRebase.applyAutoRebase(viewerPRs: [pr(head: head)])
            let deadline = Date().addingTimeInterval(60)
            while !tracker.autoRebaseInFlight.isEmpty {
                guard Date() < deadline else {
                    Issue.record("auto-rebase attempt did not finish")
                    return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        var link: SessionLink? { state.links[session.id]?.first { $0.linkType == .pr } }
        var storedLink: SessionLink? { store.data.links.first { $0.linkType == .pr } }
        var hostUpdates: [[String]] { gh.calls.filter { $0.contains("update-branch") } }
    }

    /// Whole seconds, so commit dates and `store.json` round-trip exactly.
    private static func wholeSecondNow() -> Date {
        Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
    }

    // MARK: - Past the limit

    @Test(arguments: [PRUpdateStrategy.rebase, .merge])
    func anOldPRIsHandedOffOnceAndNotUpdated(strategy: PRUpdateStrategy) async throws {
        let now = Self.wholeSecondNow()
        let repo = try #require(await Self.repo(mainMovedAt: now - 20 * Self.day, now: now))
        defer { try? FileManager.default.removeItem(atPath: repo.root) }
        let h = Harness(repo: repo, modernizeAfterDays: 7, strategy: strategy)
        let head = await repo.originFeature()

        try await h.poll(head: head)

        #expect(h.requests == [AutoRebaseModernizeRequest(
            sessionID: h.session.id, prURL: Self.prURL, prNumber: 1811, baseRefName: "main",
            baseBehindSince: now - 20 * Self.day, afterDays: 7)])
        #expect(await repo.originFeature() == head, "nothing was pushed")
        #expect(await repo.head() == head, "the worktree wasn't rebased or merged")
        #expect(h.hostUpdates.isEmpty, "the host wasn't asked to update the branch")
        #expect(h.pushed == 0)
        #expect(h.conflicts == 0)
        #expect(h.link?.autoRebaseModernizeHandoff?.headRefOid == head)
        #expect(h.link?.autoRebaseModernizeHandoff?.baseBehindSince == now - 20 * Self.day)
        #expect(h.storedLink?.autoRebaseModernizeHandoff == h.link?.autoRebaseModernizeHandoff)
        #expect(h.state.autoRebaseState[h.session.id]?.reason == "waiting-on-modernize")

        // The same head again, with the in-memory latch gone (as after a
        // restart): still one hand-off, still nothing pushed.
        h.tracker.autoRebaseAttempted.removeAll()
        try await h.poll(head: head)
        #expect(h.requests.count == 1)
        #expect(await repo.originFeature() == head)
    }

    /// The agent's MODERNIZE push is a new head. It clears the record, and the
    /// head, now on its base, has nothing left for auto-rebase to do.
    @Test func theAgentsModernizePushClearsTheRecord() async throws {
        let now = Self.wholeSecondNow()
        let repo = try #require(await Self.repo(mainMovedAt: now - 20 * Self.day, now: now))
        defer { try? FileManager.default.removeItem(atPath: repo.root) }
        let h = Harness(repo: repo, modernizeAfterDays: 7, strategy: .rebase)
        let old = await repo.originFeature()
        try await h.poll(head: old)
        #expect(h.requests.count == 1)

        // What /crow-modernize does on MODERNIZE with --strategy rebase.
        #expect(await repo.git(["rebase", "origin/main"]) == 0)
        #expect(await repo.git(["push", "--force-with-lease=feature:\(old)", "origin", "HEAD:feature"]) == 0)
        let new = await repo.originFeature()
        #expect(new != old)

        try await h.poll(head: new)
        #expect(h.link?.autoRebaseModernizeHandoff == nil)
        #expect(h.storedLink?.autoRebaseModernizeHandoff == nil)
        #expect(h.requests.count == 1)
        #expect(h.pushed == 0, "already on its base: nothing to push")
        #expect(await repo.originFeature() == new)
    }

    /// Review Y3: once the agent was asked, the branch's next head is its
    /// answer. A commit that doesn't bring in the base (review fixes, or the
    /// REWORK the operator asked for) leaves the head just as old, and is
    /// updated normally instead of being handed off again.
    @Test func aLaterHeadThatIsStillOldIsUpdatedNotHandedOffAgain() async throws {
        let now = Self.wholeSecondNow()
        let repo = try #require(await Self.repo(mainMovedAt: now - 20 * Self.day, now: now))
        defer { try? FileManager.default.removeItem(atPath: repo.root) }
        let h = Harness(repo: repo, modernizeAfterDays: 7, strategy: .rebase)
        try await h.poll(head: await repo.originFeature())
        #expect(h.requests.count == 1)

        // The agent's REWORK, pushed on top of the old head.
        let reworked = await AutoRebaseModernizeGateTests.offMain {
            AutoRebaseModernizeGateTests.commit("rework", in: repo.work, at: now - 3600)
            return AutoRebaseModernizeGateTests.git(["push", "origin", "feature"], in: repo.work).code
        }
        #expect(reworked == 0)
        let later = await repo.originFeature()

        try await h.poll(head: later)
        #expect(h.requests.count == 1, "asked once per PR, not once per push")
        #expect(h.pushed == 1)
        #expect(await repo.originFeature() != later, "rebased and pushed")
        #expect(h.link?.autoRebaseModernizeHandoff == nil, "on its base again: the hand-off is finished")
        #expect(h.storedLink?.autoRebaseModernizeHandoff == nil)
    }

    // MARK: - Identical to before

    @Test func withTheSettingAtZeroAnOldPRIsRebasedAsBefore() async throws {
        let now = Self.wholeSecondNow()
        let repo = try #require(await Self.repo(mainMovedAt: now - 20 * Self.day, now: now))
        defer { try? FileManager.default.removeItem(atPath: repo.root) }
        let h = Harness(repo: repo, modernizeAfterDays: 0, strategy: .rebase)
        let head = await repo.originFeature()

        try await h.poll(head: head)

        #expect(h.requests.isEmpty)
        #expect(h.pushed == 1)
        #expect(await repo.originFeature() != head)
        #expect(h.link?.autoRebaseModernizeHandoff == nil)
    }

    /// Review Y2: `/crow-modernize` records and pushes the branch on `origin`,
    /// so a fork PR is never handed to it. One GitHub says is BEHIND is
    /// rebased and pushed to the fork, as before (#1590).
    @Test func anOldForkPRIsUpdatedAsBeforeNotHandedOff() async throws {
        let now = Self.wholeSecondNow()
        let repo = try #require(await Self.repo(mainMovedAt: now - 20 * Self.day, now: now, fork: true))
        defer { try? FileManager.default.removeItem(atPath: repo.root) }
        let h = Harness(repo: repo, modernizeAfterDays: 7, strategy: .rebase)
        let head = await repo.forkFeature()

        try await h.poll(head: head)

        #expect(h.requests.isEmpty)
        #expect(h.link?.autoRebaseModernizeHandoff == nil)
        #expect(h.pushed == 1)
        #expect(await repo.forkFeature() != head, "rebased and pushed to the fork")
    }

    @Test func aPRWhoseBaseMovedRecentlyIsRebasedAsBefore() async throws {
        let now = Self.wholeSecondNow()
        let repo = try #require(await Self.repo(mainMovedAt: now - 3600, now: now))
        defer { try? FileManager.default.removeItem(atPath: repo.root) }
        let h = Harness(repo: repo, modernizeAfterDays: 7, strategy: .rebase)
        let head = await repo.originFeature()

        try await h.poll(head: head)

        // Its merge-base is 40 days old, but it has gone only an hour
        // without its base's newer commits.
        #expect(h.requests.isEmpty)
        #expect(h.pushed == 1)
        #expect(await repo.originFeature() != head)
    }
}
