import Foundation
import Testing
import CrowCore
import CrowPersistence
import CrowProvider
@testable import CrowEngine

/// crow#1972: auto-rebase pushed every open PR after each merge, so a PR Crow
/// may not merge restarted its CI over and over. A PR that is only behind is
/// now left alone when it is on Hold, or when it isn't Ship and its base doesn't
/// require up-to-date branches. A conflict is still acted on, and a Ship PR is
/// always updated.
///
/// Drives `applyAutoRebase` against real git (a bare `origin` and a clone as
/// the session's worktree) with `gh` faked. Git runs off the main actor, as in
/// `AutoRebaseModernizeGateTests`. Needs `git` on PATH.
@Suite("Auto-rebase leaves behind-only PRs alone (crow#1972)", .serialized)
@MainActor
struct AutoRebaseBehindOnlyTests {
    private static let prURL = "https://github.com/acme/tools/pull/1972"
    nonisolated private static let day: TimeInterval = 86_400

    // MARK: - git

    @discardableResult
    nonisolated private static func git(_ args: [String], in dir: String? = nil, date: Date? = nil) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git"] + (dir.map { ["-C", $0] } ?? []) + args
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

    nonisolated private static func commit(_ file: String, _ text: String, in work: String, at date: Date) {
        try? "\(text)\n".write(
            toFile: (work as NSString).appendingPathComponent(file), atomically: true, encoding: .utf8)
        git(["add", "."], in: work)
        git(["commit", "-m", text], in: work, date: date)
    }

    private struct Repo: Sendable {
        let root: String
        let origin: String
        let work: String

        /// `feature` on `origin`: the PR's head.
        func head() async -> String {
            let origin = origin
            return await Task.detached {
                AutoRebaseBehindOnlyTests.git(["rev-parse", "feature"], in: origin).out
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
        }

        /// `main` gains a commit that conflicts with the PR, from another
        /// clone, and then the worktree can no longer fetch.
        func makeOriginUnreachable(afterConflictingWith file: String) async {
            let (root, origin, work) = (root, origin, work)
            await Task.detached {
                typealias T = AutoRebaseBehindOnlyTests
                let other = (root as NSString).appendingPathComponent("other")
                T.git(["clone", origin, other])
                T.commit(file, "conflicting", in: other, at: Date())
                T.git(["push", "origin", "main"], in: other)
                T.git(["remote", "set-url", "origin", (root as NSString).appendingPathComponent("gone.git")], in: work)
            }.value
        }

        /// Point the worktree's `origin` at nothing, or back.
        func setOriginReachable(_ reachable: Bool) async {
            let (origin, work) = (origin, work)
            await Task.detached {
                AutoRebaseBehindOnlyTests.git(
                    ["remote", "set-url", "origin", reachable ? origin : origin + ".gone"], in: work)
            }.value
        }

        /// A new commit on the PR branch, pushed.
        func pushToFeature() async {
            let work = work
            await Task.detached {
                AutoRebaseBehindOnlyTests.commit("more.txt", "more", in: work, at: Date())
                AutoRebaseBehindOnlyTests.git(["push", "origin", "feature"], in: work)
            }.value
        }
    }

    /// `feature` is one commit off `main`, which then gained one commit, at
    /// `mainMovedAt`. With `conflicting`, both changed the same file.
    private static func repo(conflicting: Bool = false, mainMovedAt: Date = Date()) async throws -> Repo {
        let made = await Task.detached { () -> Repo? in
            let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("crow-1972-\(UUID().uuidString)")
            let origin = (root as NSString).appendingPathComponent("origin.git")
            let work = (root as NSString).appendingPathComponent("work")
            try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            guard git(["init", "--bare", "-b", "main", origin]).code == 0,
                  git(["clone", origin, work]).code == 0 else { return nil }
            // `GitManager` runs git with the real environment.
            git(["config", "user.name", "Test"], in: work)
            git(["config", "user.email", "test@example.com"], in: work)
            git(["config", "commit.gpgsign", "false"], in: work)
            commit("shared.txt", "base", in: work, at: mainMovedAt - 2 * day)
            git(["push", "-u", "origin", "main"], in: work)
            git(["switch", "-c", "feature"], in: work)
            commit(conflicting ? "shared.txt" : "feature.txt", "feature", in: work, at: mainMovedAt - day)
            git(["push", "-u", "origin", "feature"], in: work)
            git(["switch", "main"], in: work)
            commit(conflicting ? "shared.txt" : "main.txt", "main moved", in: work, at: mainMovedAt)
            guard git(["push", "origin", "main"], in: work).code == 0,
                  git(["switch", "feature"], in: work).code == 0 else { return nil }
            return Repo(root: root, origin: origin, work: work)
        }.value
        return try #require(made)
    }

    // MARK: - gh

    /// What GitHub says about the base's up-to-date rule.
    private enum BaseRule: Sendable, CaseIterable {
        case required, notRequired
        /// Classic protection exists and the viewer may not read it.
        case hidden
        case failing
    }

    private final class FakeGH: ShellRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        private var failing = false
        let sessionID: UUID
        let rule: BaseRule

        init(sessionID: UUID, rule: BaseRule) {
            self.sessionID = sessionID
            self.rule = rule
        }

        var ruleReads: Int { lock.withLock { reads } }
        /// Whether reading the PR's commits fails.
        var commitsFail: Bool {
            get { lock.withLock { failing } }
            set { lock.withLock { failing = newValue } }
        }

        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            if args.contains(where: { $0.hasSuffix("/pulls/1972/commits") }) {
                if commitsFail { throw ShellRunnerError.nonZeroExit(exitCode: 1, output: "HTTP 502") }
                let message = "feature\\n\\nCrow-Session: \(sessionID.uuidString)"
                return #"[{"sha":"abc","commit":{"message":""# + message + #""}}]"#
            }
            guard args.contains("ref=refs/heads/main") else { return "" }
            lock.withLock { reads += 1 }
            func ref(strict: Bool, updateRule: String) -> String {
                #"{"data":{"repository":{"ref":{"branchProtectionRule":null,"refUpdateRule":\#(updateRule),"#
                    + #""rules":{"totalCount":1,"nodes":[{"type":"REQUIRED_STATUS_CHECKS","#
                    + #""parameters":{"strictRequiredStatusChecksPolicy":\#(strict)}}]}}}}}"#
            }
            switch rule {
            case .required: return ref(strict: true, updateRule: "null")
            case .notRequired: return ref(strict: false, updateRule: "null")
            case .hidden: return ref(strict: false, updateRule: #"{"requiredStatusCheckContexts":["build"]}"#)
            case .failing: throw ShellRunnerError.nonZeroExit(exitCode: 1, output: "HTTP 502")
            }
        }
    }

    // MARK: - Harness

    @MainActor
    private final class Harness {
        let state = AppState()
        let tracker: IssueTracker
        let sessionID: UUID
        let gh: FakeGH
        var requests: [AutoRebaseModernizeRequest] = []
        var pushed = 0
        var conflicts = 0

        /// `setting` nil is a session nobody chose one for: Ask me.
        init(repo: Repo, setting: SessionAutonomy? = nil, ticket: Bool = false, rule: BaseRule = .required,
             modernizeAfterDays: Int = 7) {
            let session = Session(
                name: "feature", kind: .work,
                ticketURL: ticket ? "https://github.com/acme/tools/issues/9" : nil,
                provider: .github, mergeSetting: setting.map { .chosen($0) })
            sessionID = session.id
            gh = FakeGH(sessionID: session.id, rule: rule)
            state.sessions = [session]
            state.links[session.id] = [SessionLink(
                sessionID: session.id, label: "PR #1972", url: AutoRebaseBehindOnlyTests.prURL, linkType: .pr)]
            state.worktrees[session.id] = [SessionWorktree(
                sessionID: session.id, repoName: "tools",
                repoPath: (repo.root as NSString).appendingPathComponent("main-checkout"),
                worktreePath: repo.work, branch: "feature", isPrimary: true)]
            tracker = IssueTracker(
                appState: state, providerManager: ProviderManager(shellRunner: gh),
                store: JSONStore(directory: URL(fileURLWithPath: repo.root).appendingPathComponent("store")))
            tracker.autoMergeWatcherEnabledProvider = { false }
            tracker.autoRebaseAndResolveConflictsProvider = { true }
            tracker.prUpdateStrategyProvider = { _ in .rebase }
            tracker.modernizeAfterDaysProvider = { modernizeAfterDays }
            tracker.onAutoRebaseModernize = { [unowned self] in
                self.requests.append($0)
                return .sent
            }
            tracker.onAutoRebasePushed = { [unowned self] _, _, _, _ in self.pushed += 1 }
            tracker.onAutoRebaseConflicts = { [unowned self] _, _, _ in self.conflicts += 1 }
        }

        var hold: AutoRebaseController.BehindOnlyHold? { tracker.autoRebase.autoRebaseHolds.values.first }

        /// As if the re-check interval had passed.
        func makeRecheckDue() {
            for key in tracker.autoRebase.autoRebaseHolds.keys {
                tracker.autoRebase.autoRebaseHolds[key]?.recheckAt = .distantPast
            }
        }

        /// One watcher pass, waited out. Returns whether it dispatched.
        @discardableResult
        func poll(
            _ repo: Repo, mergeable: String = "MERGEABLE", status: String = "BLOCKED", labeled: Bool = false
        ) async throws -> Bool {
            let pr = PRRecord(
                number: 1972, url: AutoRebaseBehindOnlyTests.prURL, state: "OPEN",
                mergeable: mergeable, mergeStateStatus: status,
                headRefName: "feature", headRefOid: await repo.head(), baseRefName: "main",
                repoNameWithOwner: "acme/tools", labels: labeled ? [LabelInfo(name: "crow:merge")] : [])
            tracker.autoRebase.applyAutoRebase(viewerPRs: [pr])
            let dispatched = !tracker.autoRebaseInFlight.isEmpty
            let deadline = Date().addingTimeInterval(60)
            while !tracker.autoRebaseInFlight.isEmpty {
                guard Date() < deadline else {
                    Issue.record("auto-rebase attempt did not finish")
                    return dispatched
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            return dispatched
        }
    }

    private static func withRepo(
        conflicting: Bool = false, mainMovedAt: Date = Date(), _ body: (Repo) async throws -> Void
    ) async throws {
        let repo = try await repo(conflicting: conflicting, mainMovedAt: mainMovedAt)
        defer { try? FileManager.default.removeItem(atPath: repo.root) }
        try await body(repo)
    }

    // MARK: - Hold

    @Test func aPROnHoldThatIsOnlyBehindIsLeftAlone() async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, setting: .hold)
            let head = await repo.head()
            let first = try await h.poll(repo, status: "BEHIND")
            #expect(first)
            #expect(await repo.head() == head, "nothing was pushed")
            #expect(h.pushed == 0)
            #expect(h.hold?.reason.rawValue == "hold-behind-only")
            #expect(h.gh.ruleReads == 0, "Hold doesn't need the base's setting")
            #expect(h.state.autoRebaseState.isEmpty, "no chip: nothing is wrong")

            // Held, so the next poll doesn't look again.
            let second = try await h.poll(repo, status: "BEHIND")
            #expect(!second)
        }
    }

    /// Where the merge train acts, it alone updates a branch for being behind
    /// (crow#1983). Given back, the next poll updates it as before.
    @Test func whereTheTrainActsAShipPRThatIsOnlyBehindIsLeftToIt() async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, setting: .ship)
            var acting = ["acme/tools"]
            let train = MergeTrain(
                appState: h.state, directory: URL(fileURLWithPath: repo.root).appendingPathComponent("train"),
                shell: h.gh, enabledProvider: { false })
            train.settingsProvider = { MergeTrainSettings(actingRepos: acting) }
            h.tracker.mergeTrain = train
            let head = await repo.head()
            for status in ["BEHIND", "BLOCKED"] {
                try await h.poll(repo, status: status, labeled: true)
                #expect(await repo.head() == head && h.pushed == 0, "\(status)")
                #expect(h.hold?.reason == .mergeTrain && h.state.autoRebaseState.isEmpty)
            }
            acting = []
            try await h.poll(repo, status: "BEHIND", labeled: true)
            #expect(h.pushed == 1 && h.hold == nil)
        }
    }

    @Test func whereTheTrainActsAConflictStillGoesToTheAgent() async throws {
        try await Self.withRepo(conflicting: true) { repo in
            let h = Harness(repo: repo, setting: .ship)
            let train = MergeTrain(
                appState: h.state, directory: URL(fileURLWithPath: repo.root).appendingPathComponent("train"),
                shell: h.gh, enabledProvider: { false })
            train.settingsProvider = { MergeTrainSettings(actingRepos: ["acme/tools"]) }
            h.tracker.mergeTrain = train
            try await h.poll(repo, mergeable: "CONFLICTING", status: "DIRTY", labeled: true)
            #expect(h.conflicts == 1 && h.hold == nil)
        }
    }

    @Test func aPROnHoldWithAConflictIsHandedToItsAgent() async throws {
        try await Self.withRepo(conflicting: true) { repo in
            let h = Harness(repo: repo, setting: .hold)
            try await h.poll(repo, mergeable: "CONFLICTING", status: "DIRTY")
            #expect(h.conflicts == 1)
            #expect(h.hold == nil)
        }
    }

    /// GitHub answers UNKNOWN just after the base moves, when every other PR
    /// falls behind. Git says whether there is a conflict.
    @Test func whenGitHubSaysUnknownGitDecidesWhetherThereIsAConflict() async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, setting: .hold)
            try await h.poll(repo, mergeable: "UNKNOWN", status: "UNKNOWN")
            #expect(h.pushed == 0)
            #expect(h.hold?.reason == .onHold)
        }
        try await Self.withRepo(conflicting: true) { repo in
            let h = Harness(repo: repo, setting: .hold)
            try await h.poll(repo, mergeable: "UNKNOWN", status: "UNKNOWN")
            #expect(h.conflicts == 1)
            #expect(h.hold == nil)
        }
    }

    /// PR #2000 review: when the fetch fails, nothing says the PR is only
    /// behind. The failure must reach the retry count and the chip, as before,
    /// not be logged as a PR left alone. `main` conflicts here, which refs
    /// this attempt couldn't refresh would not show.
    @Test(arguments: ["UNKNOWN", "MERGEABLE"])
    func aFailedFetchIsAFailureNotAHold(mergeable: String) async throws {
        try await Self.withRepo { repo in
            await repo.makeOriginUnreachable(afterConflictingWith: "feature.txt")
            let h = Harness(repo: repo, setting: .hold)
            for attempt in 1...AutoRebaseController.maxAutoRebaseFailureRetries {
                try await h.poll(repo, mergeable: mergeable, status: "UNKNOWN")
                #expect(h.hold == nil)
                #expect(h.tracker.autoRebaseFailureCounts.values.first == attempt)
            }
            #expect(h.state.autoRebaseState[h.sessionID]?.reason == "rebase-failed")
        }
    }

    private enum Outage: Sendable, CaseIterable { case commitsRead, fetch }
    private enum Release: Sendable, CaseIterable { case conflict, ship, clock }

    /// PR #2000 review: a re-check that fails partway must not leave the head
    /// latched with nothing to release it. Whatever failed, a conflict, a changed
    /// setting and the clock each still get the head looked at.
    @Test(arguments: Outage.allCases, Release.allCases)
    private func aFailedRecheckDoesNotStrandAHeldPR(outage: Outage, release: Release) async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, setting: .hold)
            try await h.poll(repo)
            #expect(h.hold != nil)

            h.makeRecheckDue()
            switch outage {
            case .commitsRead:
                h.gh.commitsFail = true
                try await h.poll(repo)
                h.gh.commitsFail = false
            case .fetch:
                await repo.setOriginReachable(false)
                for _ in 1...AutoRebaseController.maxAutoRebaseFailureRetries { try await h.poll(repo) }
                #expect(h.state.autoRebaseState[h.sessionID]?.message.contains("within 15 minutes") == true)
                await repo.setOriginReachable(true)
            }
            #expect(h.hold != nil)
            let idle = try await h.poll(repo)
            #expect(!idle, "nothing changed: wait for the clock")

            switch release {
            case .conflict:
                try await h.poll(repo, mergeable: "CONFLICTING", status: "DIRTY")
                #expect(h.pushed == 1)
                #expect(h.hold == nil)
            case .ship:
                h.state.sessions[0].mergeSetting = .chosen(.ship)
                try await h.poll(repo)
                #expect(h.pushed == 1)
                #expect(h.hold == nil)
            case .clock:
                h.makeRecheckDue()
                let looked = try await h.poll(repo)
                #expect(looked)
                #expect(h.pushed == 0)
                #expect(try #require(h.hold).recheckAt > Date())
            }
            #expect(h.state.autoRebaseState.isEmpty, "the failure's chip is gone")
        }
    }

    // MARK: - The base's setting

    @Test func aBehindOnlyPRIsLeftAloneWhenTheBaseDoesNotRequireUpToDate() async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, ticket: true, rule: .notRequired)
            let head = await repo.head()
            try await h.poll(repo)
            #expect(await repo.head() == head)
            #expect(h.hold?.reason.rawValue == "up-to-date-not-required")
            #expect(h.gh.ruleReads == 1)
        }
    }

    /// The hold and the kept rule are timed by the watchers' own clock, the
    /// one the poll compares them with, so the merge pipeline simulator tests
    /// the real 15 minutes (PR #2000 review).
    @Test func holdsAreTimedByTheWatchersClock() async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, ticket: true, rule: .notRequired)
            let clock = Date(timeIntervalSinceNow: 3600)
            h.tracker.mergeIO.now = { clock }
            try await h.poll(repo)
            let due = clock + AutoRebaseController.autoRebaseUpToDateRecheckInterval
            #expect(h.hold?.recheckAt == due)
            #expect(h.tracker.autoRebase.baseUpToDateRules.values.first?.expiresAt == due)
        }
    }

    /// Required, unreadable and failing all update the PR, as before.
    @Test(arguments: [BaseRule.required, .hidden, .failing])
    private func anyOtherAnswerUpdatesThePR(rule: BaseRule) async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, ticket: true, rule: rule)
            let head = await repo.head()
            try await h.poll(repo)
            #expect(h.pushed == 1)
            #expect(await repo.head() != head)
            #expect(h.hold == nil)
            #expect(h.gh.ruleReads == 1)
            // An answer is kept for the re-check interval, a failure for about
            // one poll.
            let kept = try #require(h.tracker.autoRebase.baseUpToDateRules.values.first).expiresAt.timeIntervalSinceNow
            #expect(rule == .failing ? kept <= AutoRebaseController.baseRuleRetryInterval : kept > 300)
        }
    }

    @Test func behindFromGitHubMeansTheBaseRequiresIt() async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, ticket: true, rule: .notRequired)
            try await h.poll(repo, status: "BEHIND")
            #expect(h.pushed == 1)
            #expect(h.gh.ruleReads == 0)
        }
    }

    @Test func aConflictIsHandedOffWhateverTheBaseRequires() async throws {
        for (mergeable, status) in [("CONFLICTING", "DIRTY"), ("UNKNOWN", "UNKNOWN")] {
            try await Self.withRepo(conflicting: true) { repo in
                let h = Harness(repo: repo, ticket: true, rule: .notRequired)
                try await h.poll(repo, mergeable: mergeable, status: status)
                #expect(h.conflicts == 1, "\(mergeable)")
                #expect(h.hold == nil)
            }
        }
    }

    // MARK: - PRs set to merge

    @Test func aShipPRIsAlwaysUpdated() async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, setting: .ship, rule: .notRequired)
            try await h.poll(repo)
            #expect(h.pushed == 1)
            #expect(h.gh.ruleReads == 0)
        }
        try await Self.withRepo { repo in
            // Labeled on GitHub: the poll that sees it makes the PR Ship.
            let h = Harness(repo: repo, ticket: true, rule: .notRequired)
            h.state.sessions[0].mergeSetting = .init(mode: .ship, source: .label)
            try await h.poll(repo, labeled: true)
            #expect(h.pushed == 1)
            #expect(h.gh.ruleReads == 0)
        }
    }

    /// Ask me and a session nobody chose for follow the base's own rule, with
    /// a ticket or without (crow#1977): Crow merges neither, but the operator
    /// may, and a base that requires it won't let them while it is behind.
    @Test(arguments: [SessionAutonomy.ask, nil], [BaseRule.required, .notRequired])
    private func anAskMePRFollowsTheBasesRule(setting: SessionAutonomy?, rule: BaseRule) async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, setting: setting, rule: rule)
            try await h.poll(repo)
            #expect(h.pushed == (rule == .required ? 1 : 0))
            #expect((h.hold?.reason == .upToDateNotRequired) == (rule == .notRequired))
        }
    }

    @Test func changingHoldToShipUpdatesThePROnTheNextPoll() async throws {
        try await Self.withRepo { repo in
            let h = Harness(repo: repo, setting: .hold)
            try await h.poll(repo)
            #expect(h.pushed == 0)
            h.state.sessions[0].mergeSetting = .chosen(.ship)
            try await h.poll(repo)
            #expect(h.pushed == 1)
            #expect(h.hold == nil)
        }
    }

    // MARK: - Modernize

    @Test func anOldPROnHoldStillGoesToModernizeAndItsNextHeadIsHeld() async throws {
        try await Self.withRepo(mainMovedAt: Date() - 20 * Self.day) { repo in
            let h = Harness(repo: repo, setting: .hold)
            let head = await repo.head()
            try await h.poll(repo, status: "BEHIND")
            #expect(h.requests.count == 1)
            #expect(h.hold == nil)
            #expect(await repo.head() == head)

            // The agent's answer still lacks the base: not asked again, and
            // not pushed either.
            await repo.pushToFeature()
            let answer = await repo.head()
            #expect(answer != head)
            try await h.poll(repo, status: "BEHIND")
            #expect(h.requests.count == 1)
            #expect(h.hold?.reason == .onHold)
            #expect(await repo.head() == answer)
        }
    }

    /// A PR held while young is re-checked on the clock, which is how it
    /// reaches modernize once it is old.
    @Test func aHeldPRReachesModernizeOnceItIsOld() async throws {
        try await Self.withRepo(mainMovedAt: Date() - 20 * Self.day) { repo in
            let h = Harness(repo: repo, setting: .hold, modernizeAfterDays: 30)
            try await h.poll(repo, status: "BEHIND")
            #expect(h.hold != nil)
            #expect(h.requests.isEmpty)

            h.tracker.modernizeAfterDaysProvider = { 7 }
            h.makeRecheckDue()
            try await h.poll(repo, status: "BEHIND")
            #expect(h.requests.count == 1)
            #expect(h.hold == nil, "the hand-off's record has this head now")
            #expect(h.pushed == 0)
        }
    }

    // MARK: - Pure policy

    @Test func theHoldRule() {
        typealias C = AutoRebaseController
        for required in [true, false, nil] as [Bool?] {
            #expect(C.behindOnlyHoldReason(
                onHold: true, mergeExpected: false, baseRequiresUpToDate: required) == .onHold)
            // Hold wins over everything.
            #expect(C.behindOnlyHoldReason(
                onHold: true, mergeExpected: true, baseRequiresUpToDate: required) == .onHold)
            #expect(C.behindOnlyHoldReason(
                onHold: false, mergeExpected: true, baseRequiresUpToDate: required) == nil)
        }
        #expect(C.behindOnlyHoldReason(
            onHold: false, mergeExpected: false, baseRequiresUpToDate: false) == .upToDateNotRequired)
        #expect(C.behindOnlyHoldReason(onHold: false, mergeExpected: false, baseRequiresUpToDate: true) == nil)
        #expect(C.behindOnlyHoldReason(onHold: false, mergeExpected: false, baseRequiresUpToDate: nil) == nil)
    }

    @Test func whatReleasesAHold() {
        let now = Date()
        func pr(_ mergeable: String, _ status: String) -> PRRecord {
            PRRecord(number: 1, url: Self.prURL, state: "OPEN", mergeable: mergeable, mergeStateStatus: status)
        }
        func recheck(
            _ reason: AutoRebaseController.BehindOnlyHoldReason, _ pr: PRRecord,
            onHold: Bool? = nil, mergeExpected: Bool = false, seen: Bool = false, at: Date? = nil
        ) -> Bool {
            let hold = AutoRebaseController.BehindOnlyHold(
                reason: reason, onHold: reason == .onHold, mergeExpected: false,
                hostConflict: seen, hostBehind: seen, recheckAt: now + 900)
            return AutoRebaseController.shouldRecheckHold(
                hold, pr: pr, onHold: onHold ?? (reason == .onHold), mergeExpected: mergeExpected,
                now: at ?? now)
        }
        // GitHub still working it out, or changing its mind about a review,
        // is no reason to fetch again.
        for status in ["BEHIND", "BLOCKED", "UNKNOWN", "UNSTABLE"] {
            #expect(!recheck(.onHold, pr("UNKNOWN", status)), "\(status)")
        }
        #expect(!recheck(.upToDateNotRequired, pr("MERGEABLE", "BLOCKED")))
        #expect(recheck(.upToDateNotRequired, pr("MERGEABLE", "BEHIND")), "the base requires it now")
        #expect(recheck(.onHold, pr("CONFLICTING", "BLOCKED")))
        #expect(recheck(.onHold, pr("UNKNOWN", "DIRTY")))
        #expect(recheck(.onHold, pr("MERGEABLE", "BEHIND"), onHold: false))
        #expect(recheck(.upToDateNotRequired, pr("MERGEABLE", "BLOCKED"), mergeExpected: true))
        #expect(recheck(.onHold, pr("MERGEABLE", "BEHIND"), at: now + 900))
        // Already seen at the last look, so a re-check that failed waits.
        #expect(!recheck(.onHold, pr("CONFLICTING", "DIRTY"), seen: true))
        #expect(!recheck(.upToDateNotRequired, pr("MERGEABLE", "BEHIND"), seen: true))
    }
}
