import CrowCore
import CrowGit
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// A fetch that was stopped because its remote went silent is one failed
/// attempt: no rebase in the same attempt, which would wait for that remote
/// again, and the usual bounded retries after it.
@Suite("Auto-rebase and a silent remote")
@MainActor
struct AutoRebaseSilentRemoteTests {
    final class SilentGit: BranchUpdating, @unchecked Sendable {
        var probes = 0
        var updates = 0
        func behindBase(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> BaseBehindState {
            probes += 1
            return .timedOut("git fetch got no answer for 120 s in \(worktreePath)")
        }
        func baseBehindSince(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> BaseBehindSince { .notBehind }
        func mergeConflictsWithBase(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> BaseConflictState { .clean }
        func rebaseOntoBase(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> RebaseOutcome {
            updates += 1
            return .rebasedAndPushed
        }
        func mergeBaseIntoBranch(
            worktreePath: String, branch: String, baseBranch: String, head: HeadRemote
        ) async -> RebaseOutcome {
            updates += 1
            return .mergedAndPushed
        }
    }

    struct NoGH: ShellRunner {
        func run(args: [String], env: [String: String], cwd: String?) async throws -> String {
            Issue.record("gh was asked about a PR whose fetch failed: \(args)")
            return ""
        }
    }

    @Test func eachAttemptWaitsOnceAndTheThirdOneTellsThePerson() async throws {
        let state = AppState(), git = SilentGit()
        let session = Session(name: "feature", kind: .work, provider: .github)
        let url = "https://github.com/acme/tools/pull/7"
        state.sessions = [session]
        state.links[session.id] = [SessionLink(sessionID: session.id, label: "PR #7", url: url, linkType: .pr)]
        state.worktrees[session.id] = [SessionWorktree(
            sessionID: session.id, repoName: "tools", repoPath: "/none/tools", worktreePath: "/none/tools-7",
            branch: "feature", isPrimary: true)]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("silent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tracker = IssueTracker(
            appState: state, providerManager: ProviderManager(shellRunner: NoGH()),
            store: JSONStore(directory: directory))
        var attempts: [@MainActor () async -> Void] = []
        tracker.mergeIO.git = git
        tracker.mergeIO.spawn = { attempts.append($0) }
        tracker.autoMergeWatcherEnabledProvider = { false }
        tracker.autoRebaseAndResolveConflictsProvider = { true }
        let pr = PRRecord(
            number: 7, url: url, state: "OPEN", mergeable: "MERGEABLE", mergeStateStatus: "BEHIND",
            headRefName: "feature", headRefOid: "abc", baseRefName: "main", repoNameWithOwner: "acme/tools")

        for attempt in 1...4 {
            tracker.autoRebase.applyAutoRebase(viewerPRs: [pr])
            for run in attempts { await run() }
            attempts = []
            #expect(git.probes == min(attempt, 3))
            #expect(git.updates == 0)
            #expect((state.autoRebaseState[session.id] != nil) == (attempt >= 3))
        }
        #expect(state.autoRebaseState[session.id]?.phase == .blocked)
    }

    @Test func crowdGivesEachCloneItsOwnLine() {
        let io = MergeControllerIO.live(providerManager: ProviderManager(shellRunner: NoGH()))
        #expect(io.git is PerCloneBranchUpdating)
    }
}
