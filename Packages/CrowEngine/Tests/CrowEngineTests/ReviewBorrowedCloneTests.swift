import CrowCore
import CrowPersistence
import CrowProvider
import Foundation
import Testing
@testable import CrowEngine

/// A new review clone takes the objects a workspace's clone has and downloads
/// the rest. These run `prepareReviewClone` with real git against a local bare
/// origin: no network, no global or system git config, and a stand-in for `gh`
/// that logs its arguments and clones from that origin. One at a time: each
/// runs dozens of git commands, which would hold up the tests beside them.
@Suite("Review clone borrows from a local clone", .serialized)
struct ReviewBorrowedCloneTests {

    // MARK: The review is of what the remote has

    @Test func borrowsAndReviewsTheRemoteHead() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let before = try f.snapshot(f.lender)

        let clone = try await f.prepare()

        #expect(f.ghCalls == [
            "repo clone acme/repo \(f.making) -- --no-checkout --reference-if-able \(f.lender) --dissociate",
        ])
        #expect(f.out("-C", clone, "rev-parse", "HEAD") == f.prHead)
        #expect(f.out("-C", clone, "rev-parse", "--abbrev-ref", "HEAD@{upstream}") == "origin/pr-branch")
        #expect(f.out("-C", clone, "status", "--porcelain", "--untracked-files=no") == "")
        // Already at the head, so nothing was fetched a second time.
        #expect(!f.exists("\(clone)/.git/FETCH_HEAD"))
        #expect(try f.inReviews() == ["repo-pr-7"])
        #expect(try f.snapshot(f.lender) == before, "the operator's clone is only read")
    }

    /// The local clone never saw the PR, and holds an older version of its
    /// branch that was then force-pushed away.
    @Test func aStaleCloneAndAForcePushStillGiveTheRemoteHead() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.git("-C", f.lender, "fetch", "-q", f.origin, "+refs/heads/*:refs/remotes/origin/*")
        try f.git("-C", f.seed, "checkout", "-q", "pr-branch")
        try f.git("-C", f.seed, "reset", "-q", "--hard", "main")
        let forced = try f.commit("pr.txt", "forced\n", push: "pr-branch")
        try f.git("-C", f.seed, "checkout", "-q", "main")
        _ = try f.commit("README.md", "main moved\n", push: "main")

        let clone = try await f.prepare(head: forced)

        #expect(f.out("-C", clone, "rev-parse", "HEAD") == forced)
        #expect(f.status("-C", clone, "cat-file", "-e", f.prHead) != 0, "the version pushed away isn't brought back")
        #expect(f.status("-C", clone, "fsck", "--full", "--strict") == 0)
    }

    /// A push between asking GitHub about the PR and the clone: the clone
    /// isn't at the head it was told, so it fetches and pulls as before.
    @Test func aPushDuringTheKickoffIsPickedUp() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.git("-C", f.seed, "checkout", "-q", "pr-branch")
        let newer = try f.commit("pr.txt", "newer\n", push: "pr-branch")

        let clone = try await f.prepare(head: f.prHead)

        #expect(f.out("-C", clone, "rev-parse", "HEAD") == newer)
        #expect(f.exists("\(clone)/.git/FETCH_HEAD"))
    }

    /// A fork's branch isn't in the repo. As before, the clone is left on the
    /// default branch, and the review skill's `gh pr checkout` gets the head.
    @Test func aForksPRIsLeftOnTheDefaultBranch() async throws {
        let f = try Fixture()
        defer { f.remove() }

        let clone = try await f.prepare(branch: "only-in-the-fork", head: String(repeating: "a", count: 40))

        #expect(f.out("-C", clone, "rev-parse", "--abbrev-ref", "HEAD") == "main")
        #expect(f.out("-C", clone, "rev-parse", "HEAD") == f.out("-C", f.origin, "rev-parse", "main"))
        #expect(f.out("-C", clone, "status", "--porcelain", "--untracked-files=no") == "")
        #expect(f.exists("\(clone)/README.md"))
    }

    /// A PR from the default branch (`main` into a release branch): the clone
    /// is on it already, with no files yet.
    @Test func aPRFromTheDefaultBranchGetsItsFiles() async throws {
        let f = try Fixture()
        defer { f.remove() }

        let clone = try await f.prepare(branch: "main", head: f.prBase)

        #expect(f.exists("\(clone)/README.md"))
        #expect(f.out("-C", clone, "status", "--porcelain", "--untracked-files=no") == "")
        #expect(!f.exists("\(clone)/.git/FETCH_HEAD"))
    }

    /// With the fetch and pull skipped, only the clone's own checkout is left
    /// to settle the index after (``FreshGitIndex``).
    @Test func theIndexSettlesWithoutAPull() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let template = "\(f.root)/template"
        try FileManager.default.createDirectory(atPath: "\(template)/.git/hooks", withIntermediateDirectories: true)
        try keepIndexInTheSecond(of: "README.md", hook: "post-checkout", in: template)

        let clone = try await f.prepare(extraEnv: ["GIT_TEMPLATE_DIR": "\(template)/.git"])

        #expect(!f.exists("\(clone)/.git/FETCH_HEAD"))
        #expect(try await indexSettles(clone, after: "README.md"))
    }

    // MARK: Nothing private comes along, and the clone stands alone

    @Test func unpushedWorkConfigAndHooksStayBehind() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.git("-C", f.lender, "checkout", "-q", "-b", "secret-plan")
        try f.write("\(f.lender)/secret.txt", "unpushed\n")
        try f.git("-C", f.lender, "add", "secret.txt")
        try f.git("-C", f.lender, "commit", "-q", "-m", "unpushed")
        let commit = f.out("-C", f.lender, "rev-parse", "HEAD")
        let blob = f.out("-C", f.lender, "rev-parse", "HEAD:secret.txt")
        try f.git("-C", f.lender, "repack", "-adq")
        try f.write("\(f.lender)/README.md", "stashed\n")
        try f.git("-C", f.lender, "stash")
        let stash = f.out("-C", f.lender, "rev-parse", "stash@{0}")
        try f.git("-C", f.lender, "config", "http.extraHeader", "Authorization: token-in-config")
        try f.git("-C", f.lender, "replace", f.prBase, commit)
        try f.write("\(f.lender)/.git/hooks/post-checkout", "#!/bin/sh\ntouch '\(f.root)/hook-ran'\n", mode: 0o755)

        let clone = try await f.prepare()

        #expect(f.ghCalls.first?.contains("--dissociate") == true)
        for object in [commit, blob, stash] {
            #expect(f.status("-C", clone, "cat-file", "-e", object) != 0)
        }
        #expect(f.out("-C", clone, "for-each-ref", "--format=%(refname)").split(separator: "\n").sorted() == [
            "refs/heads/main", "refs/heads/pr-branch", "refs/remotes/origin/HEAD",
            "refs/remotes/origin/main", "refs/remotes/origin/pr-branch",
        ])
        let config = try String(contentsOfFile: "\(clone)/.git/config", encoding: .utf8)
        #expect(!config.contains("extraHeader") && !config.contains("pack") && !config.contains(f.lender))
        #expect(!f.exists("\(clone)/.git/hooks/post-checkout"))
        #expect(!f.exists("\(f.root)/hook-ran"))
    }

    @Test func worksAfterTheLocalCloneIsDeleted() async throws {
        let f = try Fixture()
        defer { f.remove() }

        let clone = try await f.prepare()
        #expect(f.ghCalls.first?.contains("--dissociate") == true)
        try FileManager.default.removeItem(atPath: f.lender)

        #expect(!f.exists("\(clone)/.git/objects/info/alternates"))
        #expect(f.status("-C", clone, "fsck", "--full", "--strict") == 0)
        #expect(f.out("-C", clone, "log", "--all", "--format=%s").contains("pr"))
    }

    // MARK: When borrowing fails

    /// Every pack of the local clone is damaged.
    @Test func aCorruptLocalCloneFallsBackToAPlainClone() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.git("-C", f.lender, "repack", "-adq")
        let packs = "\(f.lender)/.git/objects/pack"
        for name in try FileManager.default.contentsOfDirectory(atPath: packs) where name.hasSuffix(".pack") {
            var data = try Data(contentsOf: URL(fileURLWithPath: "\(packs)/\(name)"))
            for i in 12..<(data.count - 20) { data[i] ^= 0x5A }
            try FileManager.default.removeItem(atPath: "\(packs)/\(name)")
            try data.write(to: URL(fileURLWithPath: "\(packs)/\(name)"))
        }

        let clone = try await f.prepare()

        #expect(f.ghCalls.count == 2)
        #expect(f.ghCalls.last == "repo clone acme/repo \(f.making) -- --no-checkout")
        #expect(f.out("-C", clone, "rev-parse", "HEAD") == f.prHead)
        #expect(f.status("-C", clone, "fsck", "--full", "--strict") == 0)
    }

    /// A pack index of the local clone that gives README.md's hash to another
    /// file's content. git reads and copies that without noticing, so only
    /// the hashing of the copy stands in the way.
    @Test func aTamperedLocalCloneFallsBackToAPlainClone() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.swapInPackIndex(
            f.out("-C", f.lender, "rev-parse", "HEAD:README.md"), f.out("-C", f.lender, "rev-parse", "HEAD:other.txt"))
        #expect(f.out("-C", f.lender, "show", "HEAD:README.md") == "other", "git is fooled")

        let clone = try await f.prepare()

        #expect(f.ghCalls.count == 2)
        #expect(f.out("-C", clone, "show", "HEAD:README.md") == "one")
    }

    /// What a killed attempt left must not make the second one refuse.
    @Test func aKilledAttemptIsClearedBeforeThePlainClone() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.write("\(f.root)/fail-borrowing", "")

        let clone = try await f.prepare()

        #expect(f.ghCalls.count == 2)
        #expect(!f.exists("\(clone)/half-done"))
        #expect(f.out("-C", clone, "rev-parse", "HEAD") == f.prHead)
    }

    /// The kickoff's time limit cancels it. That must not start a download.
    @Test func aCancelledAttemptIsNotTriedAgain() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.write("\(f.root)/hang", "")
        let task = Task { try await f.prepare() }
        while f.ghCalls.isEmpty, !Task.isCancelled { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()

        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(f.ghCalls.count == 1)
        #expect(try f.inReviews() == [])
    }

    // MARK: Only what the attempt made is deleted

    /// After the kickoff's time limit the next one starts while the first's
    /// git may still be stopping. Neither may delete the other's clone.
    @Test func twoAttemptsAtOnceLeaveEachOtherAlone() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.write("\(f.root)/hang", "")
        let first = Task { try await f.prepare() }
        while try f.inReviews().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try FileManager.default.removeItem(atPath: "\(f.root)/hang")

        let clone = try await f.prepare()
        let both = try f.inReviews()
        #expect(both.count == 2 && both.contains("repo-pr-7"), "the first one's folder is still there: \(both)")
        first.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }

        #expect(try f.inReviews() == ["repo-pr-7"])
        #expect(f.out("-C", clone, "rev-parse", "HEAD") == f.prHead)
        #expect(f.out("-C", clone, "status", "--porcelain", "--untracked-files=no") == "")
    }

    /// `crow add-worktree` takes paths under `crow-reviews/`. A worktree's
    /// `.git` is a file, so it has no `.git/index`.
    @Test func aWorktreeAtTheReviewsPathIsKept() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.git("-C", f.lender, "worktree", "add", "-q", "-b", "mine", f.clonePath)
        try f.write("\(f.clonePath)/notes.txt", "not committed\n")

        _ = try? await f.prepare()

        #expect(f.ghCalls.isEmpty)
        #expect(try String(contentsOfFile: "\(f.clonePath)/notes.txt", encoding: .utf8) == "not committed\n")
        #expect(f.status("-C", f.clonePath, "rev-parse", "--verify", "mine") == 0)
    }

    /// Work that turns up at the review's path while the clone is being made.
    @Test(arguments: [(".claude/.cc-writes/x", true), ("notes.txt", false)])
    func whatTurnsUpDuringTheCloneIsReplacedOnlyIfALeftover(file: String, replaced: Bool) async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.write("\(f.root)/turns-up", file)

        let result = await Task { try await f.prepare() }.result

        #expect(((try? result.get()) != nil) == replaced)
        #expect(f.exists("\(f.clonePath)/\(file)") == !replaced)
        #expect(try f.inReviews() == ["repo-pr-7"])
    }

    /// Crow or the Mac stopped during a clone. Its folder goes a day later;
    /// until then a git that outlived crowd may be writing there.
    @Test func anAbandonedCloneIsRemovedAfterADay() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let fm = FileManager.default
        let reviews = DevRootLayout.reviewsDir(devRoot: f.devRoot)
        for (name, age) in [(".cloning-old", 25.0), (".cloning-new", 23.0), ("other-pr-1", 99.0)] {
            try fm.createDirectory(atPath: "\(reviews)/\(name)/.git", withIntermediateDirectories: true)
            try fm.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -age * 3600)], ofItemAtPath: "\(reviews)/\(name)")
        }

        _ = try await f.prepare()

        #expect(try f.inReviews() == [".cloning-new", "other-pr-1", "repo-pr-7"])
    }

    /// The files can't be written (a full disk, a filter that fails): no
    /// review is started in an empty folder.
    @Test func aCheckoutThatFailsFailsTheKickoff() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.git("-C", f.seed, "checkout", "-q", "main")
        _ = try f.commit(".gitattributes", "*.txt filter=broken\n", push: "main")
        try f.git("-C", f.seed, "checkout", "-q", "pr-branch")
        try f.git("-C", f.seed, "rebase", "-q", "main")
        try f.git("-C", f.seed, "push", "-q", "-f", f.origin, "pr-branch")
        let broken = ["GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": "filter.broken.smudge", "GIT_CONFIG_VALUE_0": "false",
                      "GIT_CONFIG_KEY_1": "filter.broken.required", "GIT_CONFIG_VALUE_1": "true"]

        let error = await #expect(throws: NSError.self) { _ = try await f.prepare(extraEnv: broken) }

        #expect(error?.localizedDescription.contains("Failed to clone acme/repo") == true)
        #expect(try f.inReviews() == [], "the next kickoff starts over")
    }

    @Test func aRepoThatCantBeClonedFailsWithTheSecondError() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try FileManager.default.removeItem(atPath: f.origin)

        let error = await #expect(throws: NSError.self) { _ = try await f.prepare() }

        #expect(error?.localizedDescription.contains("Failed to clone acme/repo") == true)
        #expect(f.ghCalls.count == 2)
        #expect(try f.inReviews() == [])
    }

    /// A review whose clone was deleted (crow#1921) gets a new one the same
    /// way, and a later round of a clone that is there still fetches.
    @Test func aLostCloneIsMadeAgainAndALaterRoundFetches() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let clone = try await f.prepare()
        try FileManager.default.removeItem(atPath: clone)
        _ = try await f.prepare()
        #expect(f.ghCalls.count == 2)
        #expect(f.ghCalls[0] == f.ghCalls[1])

        try f.git("-C", f.seed, "checkout", "-q", "pr-branch")
        let second = try f.commit("pr.txt", "round two\n", push: "pr-branch")
        _ = try await f.prepare(head: second)
        #expect(f.ghCalls.count == 2)
        #expect(f.out("-C", clone, "rev-parse", "HEAD") == second)
    }

    // MARK: Which clone lends

    @Test func onlyACompleteCloneOfTheSameGitHubRepoLends() throws {
        let f = try Fixture()
        defer { f.remove() }
        func lender() -> String? {
            ReviewSessionController.lendingClone(ofGitHubRepo: "Acme/Repo", config: f.config, devRoot: f.devRoot)
        }
        #expect(lender() == f.lender)

        for url in ["git@github.com:acme/repo.git", "ssh://git@github.com/Acme/Repo", "https://x:y@github.com/acme/repo/"] {
            try f.git("-C", f.lender, "remote", "set-url", "origin", url)
            #expect(lender() == f.lender, "\(url)")
        }
        // The same folder name, another repo.
        for url in ["https://github.com/other/repo.git", "https://gitlab.com/acme/repo.git",
                    "https://github.com.evil.example/acme/repo.git", "/tmp/acme/repo"] {
            try f.git("-C", f.lender, "remote", "set-url", "origin", url)
            #expect(lender() == nil, "\(url)")
        }
        try f.git("-C", f.lender, "remote", "set-url", "origin", "https://github.com/acme/repo.git")
        try f.git("-C", f.lender, "config", "remote.origin.promisor", "true")
        #expect(lender() == nil, "a partial clone")
        try f.git("-C", f.lender, "config", "--unset", "remote.origin.promisor")
        try f.write("\(f.lender)/.git/shallow", f.prBase)
        #expect(lender() == nil, "a shallow clone")
    }

    @Test func aWorktreesCloneLendsButAnotherReviewsDoesNot() throws {
        let f = try Fixture()
        defer { f.remove() }
        // The workspace folder holds only a worktree; its clone is elsewhere.
        let elsewhere = "\(f.devRoot)/Elsewhere/repo"
        try FileManager.default.createDirectory(atPath: "\(f.devRoot)/Elsewhere", withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: f.lender, toPath: elsewhere)
        let worktree = "\(f.devRoot)/Work/repo-1-fix"
        try f.git("-C", elsewhere, "worktree", "add", "-q", "--detach", worktree)
        func lender() -> String? {
            ReviewSessionController.lendingClone(ofGitHubRepo: "acme/repo", config: f.config, devRoot: f.devRoot)
        }
        #expect(lender() == elsewhere)

        let reviews = DevRootLayout.reviewsDir(devRoot: f.devRoot)
        try FileManager.default.createDirectory(atPath: reviews, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: elsewhere, toPath: "\(reviews)/repo-pr-1")
        try f.git("-C", "\(reviews)/repo-pr-1", "worktree", "repair", worktree)
        #expect(lender() == nil)
    }

    @Test func theWorkspaceThatClaimsTheRepoComesFirst() throws {
        let f = try Fixture()
        defer { f.remove() }
        let other = "\(f.devRoot)/Zed/repo"
        try FileManager.default.createDirectory(atPath: "\(f.devRoot)/Zed", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: f.lender, toPath: other)
        func lender(_ claims: [String]) -> String? {
            let config = AppConfig(workspaces: f.config.workspaces + [WorkspaceInfo(name: "Zed", alwaysInclude: claims)])
            return ReviewSessionController.lendingClone(ofGitHubRepo: "acme/repo", config: config, devRoot: f.devRoot)
        }
        #expect(lender([]) == f.lender)
        #expect(lender(["acme/*"]) == other)
    }

    @Test func aSmallOrMostlyUnpackedCloneIsNotWorthIt() throws {
        #expect(!ReviewSessionController.isWorthBorrowing(packedBytes: 1_000_000, looseObjects: 0))
        #expect(ReviewSessionController.isWorthBorrowing(packedBytes: 40_000_000, looseObjects: 400))
        #expect(!ReviewSessionController.isWorthBorrowing(packedBytes: 40_000_000, looseObjects: 3_000))

        let f = try Fixture()
        defer { f.remove() }
        try FileManager.default.createDirectory(
            atPath: "\(f.lender)/.git/objects/17", withIntermediateDirectories: true)
        for i in 0..<60 { try f.write("\(f.lender)/.git/objects/17/\(i)", "") }
        #expect(ReviewSessionController.lendingClone(
            ofGitHubRepo: "acme/repo", config: f.config, devRoot: f.devRoot) == nil)
    }

    @Test func noLocalCloneClonesAsBefore() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try FileManager.default.removeItem(atPath: f.lender)

        let clone = try await f.prepare()

        #expect(f.ghCalls == ["repo clone acme/repo \(f.making) -- --no-checkout"])
        #expect(f.out("-C", clone, "rev-parse", "HEAD") == f.prHead)
    }

    @Test func theGitSettingIsAddedToThoseAlreadySet() {
        let none = ReviewSessionController.borrowingEnvironment(["PATH": "/bin"])
        #expect(none == ["PATH": "/bin", "GIT_CONFIG_COUNT": "1",
                         "GIT_CONFIG_KEY_0": "pack.window", "GIT_CONFIG_VALUE_0": "0"])
        let some = ReviewSessionController.borrowingEnvironment(
            ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "a.b", "GIT_CONFIG_VALUE_0": "c"])
        #expect(some["GIT_CONFIG_COUNT"] == "2")
        #expect(some["GIT_CONFIG_KEY_0"] == "a.b")
        #expect(some["GIT_CONFIG_KEY_1"] == "pack.window")
    }

    // MARK: -

    /// A dev root with one workspace (`Work`) that holds a clone of
    /// `acme/repo`, made before the PR's branch was pushed.
    private struct Fixture {
        let root: String
        var origin: String { "\(root)/origin.git" }
        var seed: String { "\(root)/seed" }
        var devRoot: String { "\(root)/dev" }
        var lender: String { "\(devRoot)/Work/repo" }
        var clonePath: String {
            ReviewSessionController.reviewClonePath(devRoot: devRoot, repoName: "repo", prNumber: 7)
        }
        let env: [String: String]
        let config = AppConfig(workspaces: [WorkspaceInfo(name: "Work")])
        private(set) var prBase = ""
        private(set) var prHead = ""

        init() throws {
            let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("crow-borrow-\(UUID().uuidString)")
            try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
            root = StartWorkCloneScan.realPath(base)
            env = [
                "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                "HOME": root, "XDG_CONFIG_HOME": "\(root)/xdg",
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
                "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
            ]
            try git("init", "-q", "--bare", "-b", "main", origin)
            try git("init", "-q", "-b", "main", seed)
            // Big enough to be worth borrowing.
            let random = try #require(FileHandle(forReadingAtPath: "/dev/urandom"))
            try random.readData(ofLength: 2_500_000).write(to: URL(fileURLWithPath: "\(seed)/big.bin"))
            try write("\(seed)/other.txt", "other\n")
            prBase = try commit("README.md", "one\n", push: "main")
            try FileManager.default.createDirectory(atPath: "\(devRoot)/Work", withIntermediateDirectories: true)
            try git("clone", "-q", origin, lender)
            try git("-C", lender, "repack", "-adq")
            try git("-C", lender, "remote", "set-url", "origin", "https://github.com/acme/repo.git")
            try git("-C", seed, "checkout", "-q", "-b", "pr-branch")
            prHead = try commit("pr.txt", "pr\n", push: "pr-branch")
            try ConfigStore.saveConfig(config, devRoot: devRoot)
            // `file://`, because git copies a plain path's objects as they are.
            // `fail-borrowing` stands for git being killed part way.
            try write("\(root)/fake-gh", """
                #!/bin/sh
                echo "$*" >> '\(root)/gh.log'
                dir=$4
                shift 4
                [ "$1" = "--" ] && shift
                if [ $# -gt 1 ] && [ -e '\(root)/fail-borrowing' ]; then
                  mkdir -p "$dir/.git"; touch "$dir/half-done"; exit 137
                fi
                if [ -e '\(root)/hang' ]; then mkdir -p "$dir/.git"; exec sleep 60; fi
                if [ -e '\(root)/turns-up' ]; then
                  file='\(clonePath)'/$(cat '\(root)/turns-up')
                  mkdir -p "$(dirname "$file")"; touch "$file"
                fi
                exec git clone -q "$@" 'file://\(origin)' "$dir"
                """, mode: 0o755)
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }

        func prepare(
            branch: String = "pr-branch", head: String? = nil, extraEnv: [String: String] = [:]
        ) async throws -> String {
            try await ReviewSessionController.prepareReviewClone(
                prURL: "https://github.com/acme/repo/pull/7", repoSlug: "acme/repo", repoName: "repo",
                prNumber: 7, devRoot: devRoot, env: env.merging(extraEnv) { $1 }, reviewAgentKind: .claudeCode,
                prMetadata: PRMetadata(
                    title: "PR", number: 7, headRefName: branch, headRefOid: head ?? prHead, baseRefName: "main"),
                gh: "\(root)/fake-gh").clonePath
        }

        /// Where ``ghCalls`` says the clone is made: a folder beside the
        /// review's, without the part that differs each time.
        var making: String { "\(DevRootLayout.reviewsDir(devRoot: devRoot))/.cloning-repo-pr-7-*" }

        var ghCalls: [String] {
            ((try? String(contentsOfFile: "\(root)/gh.log", encoding: .utf8)) ?? "")
                .replacingOccurrences(of: "repo-pr-7-[0-9A-F-]{36}", with: "repo-pr-7-*", options: .regularExpression)
                .split(separator: "\n").map(String.init)
        }

        func inReviews() throws -> [String] {
            let dir = DevRootLayout.reviewsDir(devRoot: devRoot)
            return exists(dir) ? try FileManager.default.contentsOfDirectory(atPath: dir).sorted() : []
        }

        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

        func write(_ path: String, _ text: String, mode: Int = 0o644) throws {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }

        func commit(_ file: String, _ text: String, push branch: String) throws -> String {
            try write("\(seed)/\(file)", text)
            try git("-C", seed, "add", "-A")
            try git("-C", seed, "commit", "-q", "-m", branch == "main" ? "main" : "pr")
            try git("-C", seed, "push", "-q", "-f", origin, branch)
            return out("-C", seed, "rev-parse", "HEAD")
        }

        /// Swap where the local clone's one pack index (version 2) says two
        /// objects are: their checksums and offsets. The reverse index, which
        /// git makes up when there is none, would give the swap away.
        func swapInPackIndex(_ a: String, _ b: String) throws {
            let packs = "\(lender)/.git/objects/pack"
            let name = try #require(
                FileManager.default.contentsOfDirectory(atPath: packs).first { $0.hasSuffix(".idx") })
            var data = [UInt8](try Data(contentsOf: URL(fileURLWithPath: "\(packs)/\(name)")))
            let names = 8 + 256 * 4
            let count = data[(names - 4)..<names].reduce(0) { $0 << 8 | Int($1) }
            func position(_ oid: String) -> Int? {
                (0..<count).first { i in
                    data[(names + i * 20)..<(names + i * 20 + 20)].map { String(format: "%02x", $0) }.joined() == oid
                }
            }
            let (i, j) = (try #require(position(a)), try #require(position(b)))
            for table in [names + count * 20, names + count * 24] {
                for byte in 0..<4 { data.swapAt(table + i * 4 + byte, table + j * 4 + byte) }
            }
            try FileManager.default.removeItem(atPath: "\(packs)/\(name)")
            try Data(data).write(to: URL(fileURLWithPath: "\(packs)/\(name)"))
            for reverse in try FileManager.default.contentsOfDirectory(atPath: packs) where reverse.hasSuffix(".rev") {
                try FileManager.default.removeItem(atPath: "\(packs)/\(reverse)")
            }
        }

        /// Every file under `dir`, with its size and date.
        func snapshot(_ dir: String) throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: dir).sorted().map {
                let a = try FileManager.default.attributesOfItem(atPath: "\(dir)/\($0)")
                return "\($0) \(a[.size] ?? "") \(a[.modificationDate] ?? "")"
            }
        }

        func git(_ args: String...) throws { try git(args) }
        func git(_ args: [String]) throws { try #require(run(args).status == 0, "git \(args)") }
        func out(_ args: String...) -> String { run(args).out.trimmingCharacters(in: .whitespacesAndNewlines) }
        func status(_ args: String...) -> Int32 { run(args).status }

        private func run(_ args: [String]) -> (status: Int32, out: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git"] + args
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch { return (-1, "") }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        }
    }
}
