import CrowCore
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// The board poll reads each clone's `origin` once, off the main actor, until
/// a config file that defines it changes. It used to run `git remote get-url`
/// on the main actor three times per session with no PR link, on every poll.
@Suite("Repo origin cache")
struct RepoOriginCacheTests {

    // MARK: - Fixtures

    /// A git that answers from the clone's config file, so an edit shows, and
    /// counts how often it was run.
    private final class FakeGit: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        var runs: Int { lock.withLock { paths.count } }
        func runs(in path: String) -> Int { lock.withLock { paths.filter { $0 == path }.count } }

        func run(_ path: String) -> String? {
            lock.withLock { paths.append(path) }
            guard let dirs = RepoOriginCache.Stamp.gitDirs(repoPath: path),
                  let config = try? String(contentsOfFile: dirs.common + "/config", encoding: .utf8),
                  let line = config.split(separator: "\n").first(where: { $0.contains("url = ") }) else { return nil }
            return line.replacingOccurrences(of: "url = ", with: "").trimmingCharacters(in: .whitespaces) + "\n"
        }
    }

    /// Holds a git back until the test opens it: a slow disk or a hung git.
    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var entered = 0
        func pass() async {
            entered += 1
            if !isOpen { await withCheckedContinuation { waiters.append($0) } }
        }
        /// Whether a git got here, waiting up to two minutes for one.
        func wasEntered() async -> Bool {
            let deadline = ContinuousClock.now + .seconds(120)
            while entered == 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
            return entered > 0
        }
        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private static func tempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "crow-origin-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Write a file and date it an hour back, as a config nobody just edited.
    private static func write(_ text: String, to path: String, modified: Date = Date(timeIntervalSinceNow: -3600)) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
    }

    private static func config(_ url: String) -> String { "[remote \"origin\"]\n\turl = \(url)\n" }

    private static func clone(_ path: String, origin: String) throws {
        try write(config(origin), to: path + "/.git/config")
    }

    private static func cache(
        ttl: Duration = .seconds(600), wait: Duration = .seconds(30), globals: [String] = [], _ git: FakeGit
    ) -> RepoOriginCache {
        RepoOriginCache(ttl: ttl, wait: wait, globalConfigs: globals) { git.run($0) }
    }

    private static func known(_ slug: String, _ host: String) -> RepoOriginCache.Origin {
        .known(.init(slug: slug, host: host))
    }

    // MARK: - The poll

    private struct OfflineRunner: ShellRunner {
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            throw ShellRunnerError.nonZeroExit(exitCode: 1, output: "offline")
        }
    }

    /// `count` work sessions with no PR link, spread over `clones`.
    @MainActor
    private static func tracker(sessions count: Int, clones: [String], repoName: String = "r") -> IssueTracker {
        let state = AppState()
        for i in 0..<count {
            let session = Session(name: "s\(i)", kind: .work)
            let clone = clones[i % clones.count]
            state.sessions.append(session)
            state.worktrees[session.id] = [SessionWorktree(
                sessionID: session.id, repoName: repoName, repoPath: clone, worktreePath: clone + "-\(i)",
                branch: "feature/\(i)", isPrimary: true)]
        }
        let store = JSONStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("crow-origin-store-\(UUID().uuidString)"))
        return IssueTracker(
            appState: state, providerManager: ProviderManager(shellRunner: OfflineRunner()), store: store)
    }

    private static func pr(_ slug: String, branch: String, number: Int = 7) -> PRRecord {
        PRRecord(
            number: number, url: "https://github.com/\(slug)/pull/\(number)", state: "OPEN", headRefName: branch,
            repoNameWithOwner: slug)
    }

    /// One board poll's PR-link work, as `IssueTracker.refresh()` runs it.
    @MainActor
    private static func poll(_ tracker: IssueTracker, prs: [PRRecord] = []) async {
        let fetch = BoardPoller.BoardPollFetch(
            issues: [], doneCount: 0,
            ghResult: BoardPoller.ConsolidatedGitHubResponse(
                openIssues: [], closedIssues: [], closedTotalCount: 0,
                viewerPRs: prs, reviewRequests: [], reviewedPRs: [], viewerLogin: "me", rateLimit: nil),
            githubEvents: [], staleFetch: .init(prs: [], complete: true))
        await tracker.applyPolledBoard(fetch, config: AppConfig())
        await tracker.reconciler.reconcileMissingPRLinks()
    }

    /// A sub-ticket's PR can name the epic; linked to the cascade session, its
    /// merge would complete it. So the PR search asks about other sessions only.
    @Test @MainActor func noPRIsLookedUpForACascadeSession() async throws {
        final class Asked: ShellRunner, @unchecked Sendable {
            private let lock = NSLock()
            private var calls: [String] = []
            var all: String { lock.withLock { calls.joined(separator: "\n") } }
            func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
                lock.withLock { calls.append(args.joined(separator: " ")) }
                throw ShellRunnerError.nonZeroExit(exitCode: 1, output: "offline")
            }
        }
        let dir = try Self.tempDir()
        try Self.clone(dir + "/a", origin: "https://github.com/acme/a.git")
        let asked = Asked()
        let state = AppState()
        for (number, name) in [(901, "work"), (902, "cascade")] {
            let session = Session(
                name: name, kind: .work, ticketURL: "https://github.com/acme/a/issues/\(number)", ticketNumber: number,
                provider: .github, isCascade: name == "cascade")
            state.sessions.append(session)
            state.worktrees[session.id] = [SessionWorktree(
                sessionID: session.id, repoName: "a", repoPath: dir + "/a", worktreePath: dir + "/a-\(number)",
                branch: "feature/a-\(number)-\(name)", isPrimary: true)]
        }
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(shellRunner: asked), store: JSONStore(directory: URL(
                fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("crow-cascade-store-\(UUID().uuidString)")))
        tracker.reconciler.originCache = Self.cache(FakeGit())
        await tracker.reconciler.reconcileMissingPRLinks()
        #expect(asked.all.contains("feature/a-901-work"))
        #expect(asked.all.contains("#901"))
        #expect(!asked.all.contains("902"))

        // Nor is one on its own branch linked when the board's poll brings it.
        await Self.poll(tracker, prs: [
            Self.pr("acme/a", branch: "feature/a-901-work", number: 1), Self.pr("acme/a", branch: "feature/a-902-cascade", number: 2),
        ])
        #expect(state.sessions.map { state.links(for: $0.id).map(\.url) } == [["https://github.com/acme/a/pull/1"], []])
    }

    @Test @MainActor func aHundredSessionsReadEachCloneOnceUntilItsOriginChanges() async throws {
        let dir = try Self.tempDir()
        let clones = [dir + "/a", dir + "/b"]
        try Self.clone(clones[0], origin: "https://github.com/acme/a.git")
        try Self.clone(clones[1], origin: "git@github.com:acme/b.git")
        let git = FakeGit()
        let tracker = Self.tracker(sessions: 100, clones: clones)
        tracker.reconciler.originCache = Self.cache(git)

        await Self.poll(tracker)
        #expect(git.runs == 2, "one read per clone, not three per session")
        await Self.poll(tracker)
        #expect(git.runs == 2, "nothing changed, so git isn't run")

        try Self.clone(clones[0], origin: "https://github.com/acme/renamed.git")
        await Self.poll(tracker)
        #expect(git.runs == 3 && git.runs(in: clones[0]) == 2, "only the clone that changed is read again")

        let first = try #require(tracker.appState.sessions.first)
        await Self.poll(tracker, prs: [Self.pr("acme/renamed", branch: "feature/0")])
        #expect(tracker.appState.links(for: first.id).first?.url == "https://github.com/acme/renamed/pull/7")
        #expect(git.runs == 3)
    }

    @Test @MainActor func theFirstPollLinksAPRByItsClonesOrigin() async throws {
        let clone = try Self.tempDir() + "/a"
        try Self.clone(clone, origin: "git@github.com:acme/a.git")
        let tracker = Self.tracker(sessions: 1, clones: [clone])
        tracker.reconciler.originCache = Self.cache(FakeGit())
        await Self.poll(tracker, prs: [Self.pr("acme/a", branch: "feature/0")])
        #expect(tracker.appState.links.values.first?.first?.url == "https://github.com/acme/a/pull/7")
    }

    /// A session that has its PR, with a second worktree (another repo) whose
    /// branch heads an open PR: only the second-PR pass asks for that clone.
    @MainActor
    private static func secondPRTracker(in dir: String) throws -> (tracker: IssueTracker, id: UUID, prs: [PRRecord]) {
        try clone(dir + "/infra", origin: "https://github.com/acme/infra.git")
        try clone(dir + "/other", origin: "https://github.com/acme/other.git")
        // The second session has no PR, so the later pass asks about its clone.
        let tracker = tracker(sessions: 2, clones: [dir + "/app", dir + "/other"])
        let state = tracker.appState
        let id = try #require(state.sessions.first?.id)
        state.links[id] = [SessionLink(
            sessionID: id, label: "PR #1", url: "https://github.com/acme/app/pull/1", linkType: .pr)]
        state.worktrees[id]?.append(SessionWorktree(
            sessionID: id, repoName: "infra", repoPath: dir + "/infra", worktreePath: dir + "/infra-1",
            branch: "feature/infra"))
        return (tracker, id, [pr("acme/infra", branch: "feature/infra")])
    }

    @Test @MainActor func aCloneOnlyTheSecondPRPassAsksForIsReadOnceToo() async throws {
        let dir = try Self.tempDir()
        let (tracker, id, prs) = try Self.secondPRTracker(in: dir)
        let git = FakeGit()
        tracker.reconciler.originCache = Self.cache(git)
        for _ in 0..<4 { await Self.poll(tracker, prs: prs) }
        #expect(git.runs(in: dir + "/infra") == 1)
        #expect(git.runs(in: dir + "/other") == 1)
        #expect(tracker.appState.prOffers[id]?.map(\.repo) == ["acme/infra"])
    }

    /// The offer's `since` stays too: a withdrawn and re-made offer has a new one.
    @Test @MainActor func aSlowGitDoesNotWithdrawAnOpenOffer() async throws {
        let dir = try Self.tempDir()
        let (tracker, id, prs) = try Self.secondPRTracker(in: dir)
        let git = FakeGit()
        tracker.reconciler.originCache = Self.cache(git)
        await Self.poll(tracker, prs: prs)
        let offered = try #require(tracker.appState.prOffers[id])

        // A cache with no answer yet, behind a git that doesn't return.
        let gate = Gate()
        tracker.reconciler.originCache = RepoOriginCache(wait: .milliseconds(100), globalConfigs: []) {
            await gate.pass()
            return git.run($0)
        }
        await Self.poll(tracker, prs: prs)
        #expect(tracker.appState.prOffers[id] == offered)
        await Self.poll(tracker, prs: [])
        #expect(tracker.appState.prOffers.isEmpty, "a PR that is no longer open still ends its offer")
        await gate.open()
    }

    /// A session added while git runs has no answer in this read, and isn't
    /// matched by its repo name instead.
    @Test @MainActor func aSessionAddedWhileGitRunsIsNotGuessed() async throws {
        let dir = try Self.tempDir()
        try Self.clone(dir + "/a", origin: "https://github.com/acme/a.git")
        try Self.clone(dir + "/fork", origin: "https://github.com/me/fork.git")
        let gate = Gate()
        let git = FakeGit()
        let tracker = Self.tracker(sessions: 1, clones: [dir + "/a"])
        tracker.reconciler.originCache = RepoOriginCache(wait: .seconds(120), globalConfigs: []) {
            await gate.pass()
            return git.run($0)
        }
        let poll = Task { await Self.poll(tracker, prs: [Self.pr("acme/upstream", branch: "feature/late")]) }
        try #require(await gate.wasEntered())
        let late = Session(name: "late", kind: .work)
        tracker.appState.sessions.append(late)
        tracker.appState.worktrees[late.id] = [SessionWorktree(
            sessionID: late.id, repoName: "acme/upstream", repoPath: dir + "/fork", worktreePath: dir + "/fork-1",
            branch: "feature/late", isPrimary: true)]
        await gate.open()
        await poll.value
        #expect(tracker.appState.links(for: late.id).isEmpty)
        #expect(git.runs(in: dir + "/fork") == 1, "the later pass of the same poll reads it")
    }

    // MARK: - A slow or hung git

    /// The test body runs on the main actor, so reaching the lines between
    /// "git is running" and "let it finish" is the proof that it is free.
    @Test @MainActor func theMainActorIsFreeWhileGitRuns() async throws {
        let clone = try Self.tempDir() + "/a"
        try Self.clone(clone, origin: "https://github.com/acme/a.git")
        let gate = Gate()
        let git = FakeGit()
        let tracker = Self.tracker(sessions: 100, clones: [clone])
        tracker.reconciler.originCache = RepoOriginCache(wait: .seconds(60), globalConfigs: []) {
            await gate.pass()
            return git.run($0)
        }
        var finished = false
        let poll = Task { @MainActor in
            await Self.poll(tracker, prs: [Self.pr("acme/a", branch: "feature/0")])
            finished = true
        }
        try #require(await gate.wasEntered())
        #expect(!finished, "the poll waits for git, and this ran on the main actor meanwhile")
        await gate.open()
        await poll.value
        #expect(tracker.appState.links.values.contains { $0.first?.url == "https://github.com/acme/a/pull/7" })
    }

    /// A git that outlasts the poll's wait: the poll goes on without that
    /// clone, doesn't guess its repo from the name, starts no second git for
    /// it, and has the answer once it lands.
    @Test @MainActor func aHungGitDelaysThePollOnlyByTheWaitAndIsNotStartedTwice() async throws {
        let dir = try Self.tempDir()
        try Self.clone(dir + "/slow", origin: "https://github.com/acme/slow.git")
        try Self.clone(dir + "/fine", origin: "https://github.com/acme/fine.git")
        let gate = Gate()
        let git = FakeGit()
        let tracker = Self.tracker(sessions: 2, clones: [dir + "/slow", dir + "/fine"], repoName: "guess/name")
        tracker.reconciler.originCache = RepoOriginCache(wait: .milliseconds(300), globalConfigs: []) {
            if $0.hasSuffix("/slow") { await gate.pass() }
            return git.run($0)
        }
        let slow = try #require(tracker.appState.sessions.first?.id)
        let prs = [Self.pr("guess/name", branch: "feature/0")]
        await Self.poll(tracker, prs: prs)
        try #require(await gate.wasEntered())
        await Self.poll(tracker, prs: prs)
        #expect(tracker.appState.links(for: slow).isEmpty, "no link from a guessed repo")
        #expect(await gate.entered == 1, "one git for the stuck clone, however many polls")

        // Later polls pick the answer up. More than one, since on a busy
        // machine even an unstuck read can outlast this test's short wait.
        await gate.open()
        let deadline = ContinuousClock.now + .seconds(120)
        while tracker.appState.links(for: slow).isEmpty, ContinuousClock.now < deadline {
            await Self.poll(tracker, prs: [Self.pr("acme/slow", branch: "feature/0")])
        }
        #expect(tracker.appState.links(for: slow).first?.url == "https://github.com/acme/slow/pull/7")
    }

    /// A poll asks twice. The clone that outlasted the first wait isn't
    /// waited for again: the second call would take the 120 s otherwise.
    @Test func aStuckCloneIsWaitedForOnce() async throws {
        let clone = try Self.tempDir() + "/stuck"
        try Self.clone(clone, origin: "https://github.com/acme/stuck.git")
        let gate = Gate()
        let cache = RepoOriginCache(wait: .seconds(120), globalConfigs: []) { _ in
            await gate.pass()
            return nil
        }
        let first = Task { await cache.origins(for: [clone]) }
        try #require(await gate.wasEntered())
        let asked = ContinuousClock.now
        #expect(await cache.origins(for: [clone]) == [clone: .unread])
        #expect(asked.duration(to: .now) < .seconds(60))
        await gate.open()
        _ = await first.value
    }

    /// Stuck clones hold their workers; another clone is still read.
    @Test func aStuckCloneDoesNotStopTheOthers() async throws {
        let dir = try Self.tempDir()
        let gate = Gate()
        let git = FakeGit()
        let cache = RepoOriginCache(wait: .milliseconds(300), globalConfigs: []) {
            if $0.hasSuffix("/stuck") { await gate.pass() }
            return git.run($0)
        }
        try Self.clone(dir + "/stuck", origin: "https://github.com/acme/stuck.git")
        try Self.clone(dir + "/new", origin: "https://github.com/acme/new.git")
        let stuck = dir + "/stuck", new = dir + "/new"
        #expect(await cache.origins(for: [stuck]) == [stuck: .unread])
        var second = await cache.origins(for: [stuck, new])
        let deadline = ContinuousClock.now + .seconds(120)
        while second[new] == .unread, ContinuousClock.now < deadline {
            second = await cache.origins(for: [stuck, new])
        }
        #expect(second == [stuck: .unread, new: Self.known("acme/new", "github.com")])
        await gate.open()
    }

    @Test func aGitThatRunsTooLongIsStopped() async throws {
        let script = try Self.tempDir() + "/slow-git"
        try Self.write("#!/bin/sh\nexec sleep 60\n", to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let git = RepoOriginCache.liveGit(binary: script, limit: .milliseconds(300))
        let started = ContinuousClock.now
        #expect(await git("/") == nil)
        #expect(started.duration(to: .now) < .seconds(30), "stopped long before the sleep ends")
    }

    // MARK: - When an answer is read again

    /// Two edits in one timestamp tick, to a URL of the same length.
    @Test func anEditWithTheSameSizeAndTimeIsSeen() async throws {
        let clone = try Self.tempDir() + "/a"
        let time = Date(timeIntervalSinceNow: -3600)
        try Self.write(Self.config("https://github.com/acme/one.git"), to: clone + "/.git/config", modified: time)
        let git = FakeGit()
        let cache = Self.cache(git)
        #expect(await cache.origins(for: [clone]) == [clone: Self.known("acme/one", "github.com")])
        try Self.write(Self.config("https://github.com/acme/two.git"), to: clone + "/.git/config", modified: time)
        #expect(await cache.origins(for: [clone]) == [clone: Self.known("acme/two", "github.com")])
    }

    /// A config written this moment could change again within its timestamp's
    /// tick, so its answer is used but not kept. Dated ahead here, so a slow
    /// test run can't age it.
    @Test func aJustWrittenConfigIsNotTrustedYet() async throws {
        let clone = try Self.tempDir() + "/a"
        try Self.write(Self.config("https://github.com/acme/a.git"), to: clone + "/.git/config", modified: Date(timeIntervalSinceNow: 3600))
        let cache = Self.cache(FakeGit())
        #expect(await cache.origins(for: [clone]) == [clone: Self.known("acme/a", "github.com")])
        #expect(await cache.keptPaths.isEmpty)
    }

    @Test func aRemovedAndReclonedRepoIsReadAgain() async throws {
        let clone = try Self.tempDir() + "/a"
        try Self.clone(clone, origin: "https://github.com/acme/a.git")
        let cache = Self.cache(FakeGit())
        _ = await cache.origins(for: [clone])
        try FileManager.default.removeItem(atPath: clone)
        #expect(await cache.origins(for: [clone]) == [clone: RepoOriginCache.Origin.none])
        try Self.clone(clone, origin: "https://github.com/acme/b.git")
        #expect(await cache.origins(for: [clone]) == [clone: Self.known("acme/b", "github.com")])
    }

    @Test func aMissingOriginIsNeverKept() async throws {
        let clone = try Self.tempDir() + "/a"
        try Self.write("[core]\n\tbare = false\n", to: clone + "/.git/config")
        let git = FakeGit()
        let cache = Self.cache(git)
        #expect(await cache.origins(for: [clone]) == [clone: RepoOriginCache.Origin.none])
        #expect(await cache.origins(for: [clone]) == [clone: RepoOriginCache.Origin.none])
        #expect(git.runs == 2)
        try Self.clone(clone, origin: "https://github.com/acme/a.git")
        #expect(await cache.origins(for: [clone]) == [clone: Self.known("acme/a", "github.com")])
    }

    @Test func addingAGlobalOrWorktreeConfigReadsAgain() async throws {
        let dir = try Self.tempDir()
        let clone = dir + "/a", global = dir + "/home/.gitconfig"
        try Self.clone(clone, origin: "https://github.com/acme/a.git")
        let git = FakeGit()
        let cache = Self.cache(globals: [global], git)
        _ = await cache.origins(for: [clone])
        _ = await cache.origins(for: [clone])
        #expect(git.runs == 1)
        try Self.write("[url \"x\"]\n\tinsteadOf = y\n", to: global)
        _ = await cache.origins(for: [clone])
        #expect(git.runs == 2)
        try Self.write("[remote \"origin\"]\n", to: clone + "/.git/config.worktree")
        _ = await cache.origins(for: [clone])
        #expect(git.runs == 3)
        _ = await cache.origins(for: [clone])
        #expect(git.runs == 3)
    }

    /// What no watched file shows (an `include`d file) is caught by the TTL.
    /// Meanwhile a slow git doesn't take the kept answer away.
    @Test func anExpiredAnswerIsReadAgainAndStandsUntilGitAnswers() async throws {
        let clone = try Self.tempDir() + "/a"
        try Self.clone(clone, origin: "https://github.com/acme/a.git")
        let git = FakeGit()
        let slow = Gate()
        let cache = RepoOriginCache(ttl: .zero, wait: .seconds(120), globalConfigs: []) {
            if git.runs > 0 { await slow.pass() }
            return git.run($0)
        }
        _ = await cache.origins(for: [clone])
        let second = Task { await cache.origins(for: [clone]) }
        try #require(await slow.wasEntered())
        #expect(await cache.answers == [clone: Self.known("acme/a", "github.com")])
        #expect(await cache.origins(for: [clone]) == [clone: Self.known("acme/a", "github.com")], "nor in later passes")
        await slow.open()
        #expect(await second.value == [clone: Self.known("acme/a", "github.com")])
        #expect(git.runs == 2)
    }

    @Test func aCloneNothingAsksAboutIsForgottenAfterTheTTL() async throws {
        let dir = try Self.tempDir()
        let clones = (0..<200).map { dir + "/\($0)" }
        for clone in clones { try Self.clone(clone, origin: "https://github.com/acme/a.git") }
        let long = Self.cache(FakeGit()), short = Self.cache(ttl: .zero, FakeGit())
        for cache in [long, short] {
            _ = await cache.origins(for: Set(clones))
            #expect(await cache.keptPaths.count == 200)
            _ = await cache.origins(for: [clones[0]])
        }
        #expect(await long.keptPaths.count == 200, "one call about fewer clones forgets none")
        #expect(await short.keptPaths == [clones[0]])
    }

    @Test func globalConfigPathsFollowGitsRules() {
        #expect(RepoOriginCache.globalConfigPaths(env: ["HOME": "/h"]) == ["/h/.gitconfig", "/h/.config/git/config"])
        #expect(RepoOriginCache.globalConfigPaths(env: ["HOME": "/h", "XDG_CONFIG_HOME": "/x"])
            == ["/h/.gitconfig", "/x/git/config"])
        #expect(RepoOriginCache.globalConfigPaths(env: ["HOME": "/h", "GIT_CONFIG_GLOBAL": "/g"]) == ["/g"])
    }

    // MARK: - Real git

    /// Runs git with only `global` as its user config, so a developer's own
    /// `insteadOf` rules can't change what these tests see.
    private static func isolatedGit(in dir: String, global: String) throws -> String {
        let script = dir + "/isolated-git"
        try write(
            "#!/bin/sh\nexport GIT_CONFIG_GLOBAL='\(global)' GIT_CONFIG_NOSYSTEM=1\nexec git \"$@\"\n", to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        return script
    }

    private static func age(_ path: String) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: path)
    }

    @Test(arguments: [
        ("git@github.com:acme/api.git", "acme/api", "github.com"),
        ("https://github.com/acme/api.git", "acme/api", "github.com"),
        ("https://github.com/acme/api", "acme/api", "github.com"),
        ("git@gitlab.example.com:group/sub/api.git", "group/sub/api", "gitlab.example.com"),
        ("https://gitlab.example.com/group/sub/api.git", "group/sub/api", "gitlab.example.com"),
    ])
    func realGitInACloneAndItsLinkedWorktree(url: String, slug: String, host: String) async throws {
        let dir = try Self.tempDir()
        let clone = dir + "/api", linked = dir + "/api-7-fix", global = dir + "/gitconfig"
        try Self.write("", to: global)
        let git = try Self.isolatedGit(in: dir, global: global)
        func run(_ args: String...) throws { _ = try SessionService.runShellSync([git] + args) }
        try run("init", "-q", clone)
        try run("-C", clone, "remote", "add", "origin", url)
        try run("-C", clone, "-c", "user.name=t", "-c", "user.email=t@example.com",
                "commit", "-q", "--allow-empty", "-m", "x")
        try run("-C", clone, "worktree", "add", "-q", "-b", "feature/x", linked)
        try Self.age(clone + "/.git/config")

        let cache = RepoOriginCache(
            wait: .seconds(60), globalConfigs: [global], git: RepoOriginCache.liveGit(binary: git))
        let both: Set<String> = [clone, linked]
        #expect(await cache.origins(for: both) == [clone: Self.known(slug, host), linked: Self.known(slug, host)])
        #expect(await cache.keptPaths == both, "a linked worktree's answer is kept too")

        // The shared config changes: both notice.
        try run("-C", clone, "remote", "set-url", "origin", "https://github.com/acme/moved.git")
        let moved = Self.known("acme/moved", "github.com")
        #expect(await cache.origins(for: both) == [clone: moved, linked: moved])

        // `url.insteadOf` in the global config, which `get-url` expands.
        try Self.age(clone + "/.git/config")
        _ = await cache.origins(for: both)
        try Self.write("[url \"https://git.example.com/\"]\n\tinsteadOf = https://github.com/\n", to: global)
        let expanded = Self.known("acme/moved", "git.example.com")
        #expect(await cache.origins(for: both) == [clone: expanded, linked: expanded])

        // No origin left.
        try run("-C", clone, "remote", "remove", "origin")
        #expect(await cache.origins(for: both)
            == [clone: RepoOriginCache.Origin.none, linked: RepoOriginCache.Origin.none])
        #expect(await cache.keptPaths.isEmpty)
    }

    /// `git config --worktree` puts an `origin` in the linked worktree's own
    /// `config.worktree`.
    @Test func realGitWithAPerWorktreeOrigin() async throws {
        let dir = try Self.tempDir()
        let clone = dir + "/api", linked = dir + "/api-7-fix", global = dir + "/gitconfig"
        try Self.write("", to: global)
        let git = try Self.isolatedGit(in: dir, global: global)
        func run(_ args: String...) throws { _ = try SessionService.runShellSync([git] + args) }
        try run("init", "-q", clone)
        try run("-C", clone, "config", "extensions.worktreeConfig", "true")
        try run("-C", clone, "-c", "user.name=t", "-c", "user.email=t@example.com",
                "commit", "-q", "--allow-empty", "-m", "x")
        try run("-C", clone, "worktree", "add", "-q", "-b", "feature/x", linked)
        let cache = RepoOriginCache(
            wait: .seconds(60), globalConfigs: [global], git: RepoOriginCache.liveGit(binary: git))
        try run("-C", linked, "config", "--worktree", "remote.origin.url", "https://github.com/acme/one.git")
        try Self.age(clone + "/.git/config")
        try Self.age(clone + "/.git/worktrees/api-7-fix/config.worktree")
        #expect(await cache.origins(for: [linked]) == [linked: Self.known("acme/one", "github.com")])
        #expect(await cache.keptPaths == [linked])
        try run("-C", linked, "config", "--worktree", "remote.origin.url", "https://github.com/acme/two.git")
        #expect(await cache.origins(for: [linked]) == [linked: Self.known("acme/two", "github.com")])
    }
}
