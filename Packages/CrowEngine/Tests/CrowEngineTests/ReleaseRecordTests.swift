import CrowCore
import CrowIPC
import Foundation
import Testing
@testable import CrowEngine

/// What names a release (crow#2015): the text becomes a file name, a git ref
/// and part of a GitHub query.
@Suite("ReleaseRecordID")
struct ReleaseRecordIDTests {
    @Test func theRepoIsLowercasedAndTheVersionKept() throws {
        let id = try ReleaseID("Acme/API@v0.6.0-RC.1")
        #expect(id.repo == "acme/api")
        #expect(id.version == "v0.6.0-RC.1")
        #expect("\(id)" == "acme/api@v0.6.0-RC.1")
    }

    @Test(arguments: [
        "acme/api", "acme@v1", "acme/api@", "@v1", "acme/api@v1@v2", "../api@v1", "acme/..@v1", "acme/a b@v1",
        "acme/api/x@v1", "-acme/api@v1", "acme/api@../v1", "acme/api@v1/2", "acme/api@-v1", "acme/api@v1..2",
        "acme/api@v1.", "acme/api@v1.lock", "acme/api@latest", "acme/api@v1 2", "acme/api@v1\"", "acme/api@v१",
    ])
    func anythingElseIsRefused(_ text: String) {
        #expect(throws: ReleaseError.self) { try ReleaseID(text) }
    }

    @Test func aVersionLooksForTagsOfItsOwnKind() throws {
        #expect(try ReleaseID("acme/api@v0.6.0").tagPattern == "v[0-9]*")
        #expect(try ReleaseID("acme/api@1.2").tagPattern == "[0-9]*")
        #expect(try ReleaseID("acme/api@web-v1.0").tagPattern == "web-v[0-9]*")
    }
}

/// Planning a release: what it pins, what it lists, and that it changes
/// nothing at `origin`.
@Suite("ReleaseRecordPlan")
struct ReleaseRecordPlanTests {
    let id: JSONValue = .string("acme/api@v0.6.0")

    @Test func aPlanPinsTheCommitAndListsTheChangesSinceTheLastTag() async throws {
        let repo = try await ReleaseFixture()
        let tags = try await repo.remoteTags()
        let session = UUID().uuidString
        let result = try await repo.service().plan([
            "release": id, "from_session": .string(session), "page": .string("https://claude.ai/artifact/x"),
        ])
        #expect(result["created"] == .bool(true))
        #expect(result.strings("warnings") == [])
        let release = result.release
        #expect(release["id"] == id)
        #expect(release["commit"] == .string(try await repo.head()))
        #expect(release["since"] == .string("v0.5.0"))
        #expect(release["session"] == .string(session))
        #expect(release["page"] == .string("https://claude.ai/artifact/x"))
        #expect(release["recipe"] == .null)
        #expect(release["blockers"] == .array([]))
        #expect(release.list("changes").map { $0["title"] } == [
            .string("PR 11"), .string("PR 12"), .string("Fix a typo"),
        ])
        #expect(release.list("changes")[0]["id"] == .string("#11"))
        #expect(release.list("changes")[0]["author"] == .string("sam"))
        #expect(release.list("changes")[2]["id"] == .string(String(try await repo.head().prefix(12))))
        // Room for what later steps record, and nothing in it yet.
        for key in ["approvals", "actions", "tests"] { #expect(release[key] == .array([])) }
        for key in ["run", "live"] { #expect(release[key] == .null) }

        #expect(try await repo.remoteTags() == tags)
        let reads: Set = ["ls-remote", "fetch", "rev-parse", "rev-list", "merge-base", "log"]
        #expect(Set(repo.gitRuns.compactMap(\.first)).isSubset(of: reads))
    }

    @Test func aRestartedCrowdStillHasIt() async throws {
        let repo = try await ReleaseFixture()
        let planned = try await repo.service().plan(["release": id]).release
        #expect(try repo.service().get(["release": id]).release == planned)
        let file = repo.storeFolder.appendingPathComponent("records/acme/api/v0.6.0.json")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func planningAgainKeepsThePinTheHoldsAndTheOrder() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        let pinned = try await service.plan(["release": id]).release["commit"]
        _ = try service.hold(["release": id, "reason": .string("Wait for the docs")])
        try await repo.commit("Add a cache (#13)")
        try await repo.push()

        let again = try await service.plan(["release": id])
        #expect(again["created"] == .bool(false))
        #expect(again.release["commit"] == pinned)
        #expect(again.release.list("changes").count == 3)
        #expect(again.release.list("holds").count == 1)

        let words = await refusal { _ = try await service.plan(["release": id, "commit": .string("main")]) }
        #expect(words.contains("Pass --move"))
        let moved = try await service.plan(["release": id, "commit": .string("main"), "move": .bool(true)])
        #expect(moved.release["commit"] == .string(try await repo.head()))
        #expect(moved.release.list("changes").count == 4)
        #expect(moved.release.list("holds").count == 1)
    }

    @Test func aPlanCrowActedOnStaysAsItIs() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        _ = try await service.plan(["release": id])
        try service.store.transaction { store in
            var record = try #require(try store.record(ReleaseID("acme/api@v0.6.0")))
            record.actions = [ReleaseAction(id: "a1", kind: "tag", approval: nil, startedAt: repo.now)]
            try store.save(record)
        }
        let words = await refusal { _ = try await service.plan(["release": id]) }
        #expect(words.contains("plan the next version"))
    }

    @Test func aVersionOriginHasIsRefused() async throws {
        let repo = try await ReleaseFixture()
        let words = await refusal { _ = try await repo.service().plan(["release": .string("acme/api@v0.5.0")]) }
        #expect(words.contains("already has the tag v0.5.0"))
        #expect(try repo.service().list([:]).list("releases").isEmpty)
    }

    @Test func aTagThatIsOnlyInTheCloneIsNotARelease() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.clone, "tag", "v0.5.9", "origin/main")
        #expect(try await repo.service().plan(["release": id]).release["since"] == .string("v0.5.0"))
        #expect(try await repo.service().changes(["repo": .string("acme/api")])["since"] == .string("v0.5.0"))
    }

    @Test func anAnnotatedTagStartsAtItsCommit() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.work, "tag", "-a", "v0.5.1", "-m", "0.5.1", "HEAD~1")
        try await repo.push()
        let release = try await repo.service().plan(["release": id]).release
        #expect(release["since"] == .string("v0.5.1"))
        #expect(release["since_commit"] == .string(try await repo.head("HEAD~1")))
        #expect(release.list("changes").count == 1)
    }

    @Test func aRepoWithNoTagNeedsAStart() async throws {
        let repo = try await ReleaseFixture()
        let web: JSONValue = .string("acme/api@web-v1.0")
        let words = await refusal { _ = try await repo.service().plan(["release": web]) }
        #expect(words.contains("pass --since"))
        let start = try await repo.head("HEAD~2")
        let first = try await repo.service().plan(["release": web, "since": .string(start)])
        #expect(first.release.list("changes").count == 2)
        // The start is remembered, so planning again doesn't ask for it.
        let again = try await repo.service().plan(["release": web])
        #expect(again.release["since"] == .string(start))
    }

    /// A release candidate's tag is nearer than the start someone chose.
    @Test func aStartSomeoneChoseSurvivesPlanningAgain() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.work, "tag", "v0.6.0-rc.1", "HEAD~1")
        try await repo.push()
        let service = repo.service()
        let first = try await service.plan(["release": id, "since": .string("v0.5.0")])
        #expect(first.release.list("changes").count == 3)
        #expect(first.release["since_chosen"] == .bool(true))
        _ = try service.hold(["release": id, "reason": .string("r"), "change": .string("#11")])

        let again = try await service.plan(["release": id])
        #expect(again.release["since"] == .string("v0.5.0"))
        #expect(again.release["changes"] == first.release["changes"])
        #expect(again.strings("warnings") == [])
        // Until another start is named.
        let later = try await service.plan(["release": id, "since": .string("v0.6.0-rc.1")])
        #expect(later.release.list("changes").count == 1)
        #expect(try await service.plan(["release": id]).release["since"] == .string("v0.6.0-rc.1"))
    }

    @Test func aStartNamedByABranchStaysAtItsCommit() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.work, "push", "--quiet", "origin", "HEAD~2:refs/heads/last-release")
        let start = try await repo.head("HEAD~2")
        _ = try await repo.service().plan(["release": id, "since": .string("last-release")])
        try await repo.git(repo.work, "push", "--quiet", "origin", "HEAD:refs/heads/last-release")
        let again = try await repo.service().plan(["release": id]).release
        #expect(again["since_commit"] == .string(start))
        #expect(again.list("changes").count == 2)
    }

    @Test func aStartNobodyChoseThatMovesIsAWarning() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        #expect(try await service.plan(["release": id]).release["since_chosen"] == .bool(false))
        try await repo.git(repo.work, "tag", "v0.6.0-rc.1", "HEAD~1")
        try await repo.push()
        let again = try await service.plan(["release": id])
        #expect(again.release["since"] == .string("v0.6.0-rc.1"))
        #expect(again.strings("warnings").first?.contains("pass --since v0.5.0") == true)
        #expect(try await service.plan(["release": id]).strings("warnings") == [])
    }

    /// A fetch leaves a tag the clone has where it was.
    @Test func aTagMovedOnOriginCountsWhereItIsNow() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.work, "checkout", "--quiet", "-b", "side", "v0.5.0")
        try await repo.commit("Aside")
        try await repo.git(repo.work, "tag", "v0.5.1")
        try await repo.push()
        try await repo.git(repo.clone, "fetch", "--quiet", "origin")
        try await repo.git(repo.work, "tag", "--force", "v0.5.1", "main~1")
        try await repo.git(repo.work, "push", "--quiet", "--force", "origin", "v0.5.1")

        let release = try await repo.service().plan(["release": id]).release
        #expect(release["since"] == .string("v0.5.1"))
        #expect(release["since_commit"] == .string(try await repo.head("main~1")))
        #expect(release.list("changes").count == 1)
        #expect(try await repo.git(repo.clone, "rev-parse", "v0.5.1") != repo.git(repo.work, "rev-parse", "v0.5.1"))

        // And moved the other way, off the release, it is no start.
        try await repo.git(repo.work, "tag", "--force", "v0.5.1", "side")
        try await repo.git(repo.work, "push", "--quiet", "--force", "origin", "v0.5.1")
        #expect(try await repo.service().changes(["repo": .string("acme/api")])["since"] == .string("v0.5.0"))
    }

    @Test func aCloneThatFetchesNoTagsStillFindsTheLastOne() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.clone, "config", "remote.origin.tagOpt", "--no-tags")
        try await repo.git(repo.work, "tag", "v0.5.1", "HEAD~1")
        try await repo.push()
        #expect(try await repo.service().plan(["release": id]).release["since"] == .string("v0.5.1"))
        #expect(try await repo.git(repo.clone, "tag", "--list", "v0.5.1").isEmpty)
    }

    /// A patch tagged later on an old branch, then merged, is not the nearest.
    @Test func theNearestTagHasTheFewestCommitsAfterIt() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.work, "tag", "v0.5.5", "HEAD~1")
        try await repo.git(repo.work, "checkout", "--quiet", "-b", "old", "v0.5.0")
        try await repo.commit("Patch the old one")
        try await repo.git(repo.work, "tag", "v0.5.1")
        try await repo.git(repo.work, "checkout", "--quiet", "main")
        try await repo.git(repo.work, "merge", "--quiet", "--no-ff", "-m", "Merge old", "old")
        try await repo.push()
        #expect(try await repo.service().plan(["release": id]).release["since"] == .string("v0.5.5"))
    }

    /// Git prefers a tag to a branch of the same name.
    @Test func aTagNamedLikeTheDefaultBranchIsNotTheDefault() async throws {
        let repo = try await ReleaseFixture()
        let (tagged, tip) = (try await repo.head("HEAD~1"), try await repo.head())
        try await repo.git(repo.work, "tag", "main", tagged)
        try await repo.git(repo.work, "push", "--quiet", "origin", "refs/tags/main")
        let result = try await repo.service().plan(["release": id])
        #expect(result.release["commit"] == .string(tip))
        #expect(result.release.list("changes").count == 3)
        #expect(result.strings("warnings") == [])

        // Typed, it is the tag, which is said, and origin/main is the branch.
        func changes(_ commit: String) async throws -> [String: JSONValue] {
            try await repo.service().changes(["repo": .string("acme/api"), "commit": .string(commit)])
        }
        let typed = try await changes("main")
        #expect(typed["commit"] == .string(tagged))
        #expect(typed.strings("warnings").first?.contains("write origin/main for the branch") == true)
        let branch = try await changes("origin/main")
        #expect(branch["commit"] == .string(tip))
        #expect(branch.strings("warnings") == [])
    }

    /// A tag can be spelled as a SHA, and must not move a pin.
    @Test func aFullSHAIsThatCommitWhateverIsTagged() async throws {
        let repo = try await ReleaseFixture()
        let pinned = try await repo.service().plan(["release": id]).release
        let tip = try await repo.head()
        try await repo.git(repo.work, "push", "--quiet", "origin", "HEAD~1:refs/tags/\(tip)")
        #expect(try await repo.service().plan(["release": id]).release["commit"] == pinned["commit"])
    }

    @Test func aCommitThatIsAlreadyTaggedSaysNothingChanged() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.work, "tag", "v0.6.0-rc.1")
        try await repo.push()
        let result = try await repo.service().plan(["release": id])
        #expect(result.release.list("changes").isEmpty)
        #expect(result.strings("warnings").first?.contains("nothing changed since v0.6.0-rc.1: pass --since") == true)
    }

    /// A fetch that doesn't prune leaves the branch's ref in the clone.
    @Test func aBranchDeletedOnOriginIsGone() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.work, "checkout", "--quiet", "-b", "hotfix")
        let fix = try await repo.commit("Fix it now")
        try await repo.push()
        _ = try await repo.service().plan(["release": id, "commit": .string("hotfix")])
        try await repo.git(repo.work, "push", "--quiet", "origin", "--delete", "hotfix")

        let other: JSONValue = .string("acme/api@v0.7.0")
        let name = await refusal { _ = try await repo.service().plan(["release": other, "commit": .string("hotfix")]) }
        #expect(name.contains("isn't a commit, a tag or a branch of origin"))
        let sha = await refusal { _ = try await repo.service().plan(["release": other, "commit": .string(fix)]) }
        #expect(sha.contains("isn't on any branch of origin"))
        // The pin of the plan made before is gone from origin as well.
        #expect(await refusal { _ = try await repo.service().plan(["release": id]) }.contains("isn't on any branch"))
        // The leftover is there, and the plan didn't touch it.
        #expect(try await repo.git(repo.clone, "rev-parse", "refs/remotes/origin/hotfix").hasPrefix(fix))
    }

    @Test func aPlanWaitsForAFetchOfTheSameClone() async throws {
        let repo = try await ReleaseFixture()
        let (started, start) = AsyncStream<Void>.makeStream()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let other = Task {
            await repo.gate.queued(in: repo.clone) {
                start.finish()
                for await _ in finished {}
            }
        }
        for await _ in started {}
        let plan = Task { try await repo.service().plan(["release": id]) }
        // The fetch comes right after this answer, unless it has to wait.
        while !repo.gitAnswers.contains(where: { $0.first == "ls-remote" }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!repo.gitRuns.contains { $0.first == "fetch" })
        finish.finish()
        await other.value
        #expect(try await plan.value["created"] == .bool(true))
        #expect(repo.gitRuns.contains { $0.first == "fetch" })
    }

    @Test(arguments: [("error: cannot lock ref 'refs/remotes/origin/main'", 2), ("access is blocked", 1)])
    func onlyARefLockIsTriedAgain(_ stderr: String, _ tries: Int) async throws {
        let repo = try await ReleaseFixture()
        repo.beforeGit = { if $0.first == "fetch" { throw ReleaseError(stderr) } }
        #expect(await refusal { _ = try await repo.service().plan(["release": id]) }.contains(stderr))
        #expect(repo.gitRuns.filter { $0.first == "fetch" }.count == tries)
    }

    @Test func aCommitThatWasNotPushedIsRefused() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.clone, "commit", "--quiet", "--allow-empty", "-m", "Local only")
        let local = try await repo.git(repo.clone, "rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        let words = await refusal {
            _ = try await repo.service().plan(["release": id, "commit": .string(local)])
        }
        #expect(words.contains("push it first"))
        // A branch means origin's, not the clone's own.
        let release = try await repo.service().plan(["release": id, "commit": .string("main")]).release
        #expect(release["commit"] == .string(try await repo.head()))
    }

    @Test func aCommitOffTheDefaultBranchIsAWarning() async throws {
        let repo = try await ReleaseFixture()
        try await repo.git(repo.work, "checkout", "--quiet", "-b", "hotfix")
        try await repo.commit("Fix it now")
        try await repo.push()
        let result = try await repo.service().plan(["release": id, "commit": .string("hotfix")])
        #expect(result.strings("warnings").first?.contains("isn't on main") == true)
    }

    @Test(arguments: ["--output=/tmp/x", "no-such-branch", "HEAD; ls", "../main"])
    func aCommitThatIsNothingIsRefused(_ commit: String) async throws {
        let repo = try await ReleaseFixture()
        let words = await refusal { _ = try await repo.service().plan(["release": id, "commit": .string(commit)]) }
        #expect(words.contains("isn't a commit, a tag or a branch"))
        #expect(!repo.gitRuns.contains { $0.contains(commit) })
    }

    @Test func noCloneAndNoGitHubRecordNothing() async throws {
        let repo = try await ReleaseFixture()
        let words = await refusal { _ = try await repo.service().plan(["release": .string("acme/web@v1.0")]) }
        #expect(words.contains("no clone of acme/web"))
        repo.gitHubFails = true
        #expect(await refusal { _ = try await repo.service().plan(["release": id]) }.contains("offline"))
        #expect(try repo.service().list([:]).list("releases").isEmpty)
    }

    @Test func changesRecordsNothing() async throws {
        let repo = try await ReleaseFixture()
        let result = try await repo.service().changes(["repo": .string("Acme/API")])
        #expect(result.list("changes").count == 3)
        #expect(!FileManager.default.fileExists(atPath: repo.storeFolder.path))
    }

    @Test func aPullRequestIsOneChangeHoweverItWasMerged() {
        let commits = ["a", "b", "c", "d"].map { ReleasePlanner.Commit(sha: $0, subject: "s\($0)") }
        func pr(_ number: Int, _ merge: String?) -> ReleasePlanner.PullRequest {
            .init(number: number, title: "PR \(number)", url: "u", mergeCommit: merge)
        }
        let changes = ReleasePlanner.changes(commits, pullRequests: [
            // Rebased: a and b are both PR 1, whose merge commit is b.
            "a": [pr(1, "b")], "b": [pr(1, "b")],
            // Into a feature branch first (merge commit out of the range).
            "c": [pr(2, "z"), pr(3, "c")],
        ])
        #expect(changes.map(\.id) == ["#1", "#3", "d"])
        #expect(changes[0].commits == ["a", "b"])
    }

    @Test func onlyMergedPullRequestsOfTheRepoCount() throws {
        let nodes = [
            ReleaseFixture.pullRequest(1, title: "Open", mergeCommit: "a", state: "OPEN"),
            ReleaseFixture.pullRequest(2, title: "A fork's own", mergeCommit: "a", base: "sam/api"),
            ReleaseFixture.pullRequest(3, title: "Merged", mergeCommit: "a"),
        ]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ["data": ["repository": [
            "nameWithOwner": "acme/api", "c0": ["associatedPullRequests": ["nodes": nodes]],
        ]]]), as: UTF8.self)
        let commit = ReleasePlanner.Commit(sha: "a", subject: "s")
        #expect(try ReleasePlanner.parse(text, commits: [commit])["a"]?.map(\.number) == [3])
        // A commit GitHub doesn't know, or an answer that is no answer.
        #expect(throws: ReleaseError.self) {
            try ReleasePlanner.parse(text, commits: [commit, .init(sha: "b", subject: "s")])
        }
        #expect(throws: ReleaseError.self) { try ReleasePlanner.parse("{}", commits: [commit]) }
    }
}

/// Holds, open questions, and "B waits until A is live".
@Suite("ReleaseRecordBlockers")
struct ReleaseRecordBlockerTests {
    let app: JSONValue = .string("acme/api@v0.6.0")

    func kinds(_ result: [String: JSONValue]) -> [String] {
        result.release.list("blockers").compactMap { $0["kind"]?.stringValue }
    }

    @Test func aHoldAndAQuestionBlockUntilTheyAreCleared() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        _ = try await service.plan(["release": app])
        let held = try service.hold(["release": app, "reason": .string("The migration locks"), "change": .string("12")])
        #expect(kinds(held) == ["hold"])
        #expect(held.release.list("holds")[0]["change"] == .string("#12"))
        let asked = try service.ask(["release": app, "question": .string("Is the flag off?")])
        #expect(kinds(asked) == ["hold", "question"])

        let session = UUID().uuidString
        _ = try service.clear(["release": app, "id": .string("h1"), "from_session": .string(session)])
        #expect(await refusal { _ = try service.clear(["release": app, "id": .string("q1")]) }.contains("answer"))
        let clear = try service.clear(["release": app, "id": .string("q1"), "note": .string("Yes")])
        #expect(kinds(clear) == [])
        // Both stay in the record, with how they ended.
        #expect(clear.release.list("holds")[0]["cleared"]?.objectValue?["session"] == .string(session))
        #expect(clear.release.list("questions")[0]["cleared"]?.objectValue?["note"] == .string("Yes"))
        #expect(await refusal { _ = try service.clear(["release": app, "id": .string("h1")]) }.contains("already"))
        // The next hold gets its own id.
        #expect(try service.hold(["release": app, "reason": .string("Again")]).release.list("holds")[1]["id"] == .string("h2"))
    }

    @Test func aHoldNamesAChangeOfTheRelease() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        _ = try await service.plan(["release": app])
        let direct = String(try await repo.head().prefix(8))
        #expect(try service.hold(["release": app, "reason": .string("r"), "change": .string(direct)])
            .release.list("holds")[0]["change"] == .string(String(try await repo.head().prefix(12))))
        for change in ["99", "#99", "abc", "ffffffff"] {
            let words = await refusal {
                _ = try service.hold(["release": app, "reason": .string("r"), "change": .string(change)])
            }
            #expect(words.contains("has no change"))
        }
        #expect(await refusal { _ = try service.hold(["release": app, "reason": .string(" ")]) }.contains("reason"))
        #expect(await refusal {
            _ = try service.hold(["release": .string("acme/api@v9"), "reason": .string("r")])
        }.contains("there is no release"))
    }

    @Test func oneReleaseWaitsUntilAnotherIsLive() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        _ = try await service.plan(["release": app])
        let infra: JSONValue = .string("acme/api@v0.7.0")
        #expect(await refusal { _ = try service.order(["release": app, "after": infra]) }.contains("plan it first"))
        _ = try await service.plan(["release": infra])

        let waiting = try service.order(["release": app, "after": infra])
        #expect(kinds(waiting) == ["after"])
        #expect(waiting.release.strings("after") == ["acme/api@v0.7.0"])
        // Twice is once, and a circle would lock both for good.
        #expect(try service.order(["release": app, "after": infra]).release.strings("after").count == 1)
        #expect(await refusal { _ = try service.order(["release": infra, "after": app]) }.contains("already waits"))
        #expect(await refusal { _ = try service.order(["release": app, "after": app]) }.contains("already waits"))

        try service.store.transaction { store in
            var record = try #require(try store.record(ReleaseID("acme/api@v0.7.0")))
            record.live = ReleaseLive(at: repo.now, evidence: "test")
            try store.save(record)
        }
        #expect(kinds(try service.get(["release": app])) == [])
        #expect(try service.order(["release": app, "after": infra, "remove": .bool(true)]).release.strings("after") == [])
    }

    @Test func aReleaseWhoseRecordIsLostStillBlocks() async throws {
        let repo = try await ReleaseFixture()
        let service = repo.service()
        let infra: JSONValue = .string("acme/api@v0.7.0")
        _ = try await service.plan(["release": app])
        _ = try await service.plan(["release": infra])
        _ = try service.order(["release": app, "after": infra])
        try Data("{".utf8).write(to: service.store.recordURL(ReleaseID("acme/api@v0.7.0")))
        #expect(kinds(try service.get(["release": app])) == ["after"])
        try FileManager.default.removeItem(
            at: service.store.recordURL(ReleaseID("acme/api@v0.7.0")).appendingPathExtension("corrupt"))
        #expect(kinds(try service.get(["release": app])) == ["after"])
    }
}

/// The files: one per release, never read as empty when they can't be read.
@Suite("ReleaseRecordStore")
struct ReleaseRecordStoreTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("release-store-\(UUID().uuidString)")

    func store() -> ReleaseStore { ReleaseStore(directory: folder, log: { _ in }) }

    func record(_ id: String, at seconds: TimeInterval = 1_780_000_000) throws -> ReleaseRecord {
        ReleaseRecord(
            id: try ReleaseID(id), commit: String(repeating: "a", count: 40),
            createdAt: Date(timeIntervalSince1970: seconds), since: "v0.1", sinceCommit: String(repeating: "b", count: 40),
            changes: [])
    }

    @Test func aTestNeverUsesTheOperatorsFolder() {
        #expect(!ReleaseStore.defaultDirectory.path.contains("Application Support"))
    }

    @Test func everyFieldSurvivesTheFile() throws {
        var full = try record("acme/api@v1.0")
        full.holds = [ReleaseHold(id: "h1", change: "#1", reason: "r", at: full.createdAt, session: nil)]
        full.holds[0].cleared = ReleaseCleared(at: full.createdAt, session: "s", note: "n")
        full.questions = [ReleaseQuestion(id: "q1", change: nil, question: "?", at: full.createdAt, session: "s")]
        full.after = ["acme/infra@v2"]
        full.recipeVersion = 3
        full.approvals = [ReleaseApproval(
            id: "p1", kind: .tag, by: "sam", at: full.createdAt, commit: full.commit, recipeVersion: 3, items: ["x"])]
        full.actions = [ReleaseAction(id: "a1", kind: "tag", approval: "p1", startedAt: full.createdAt)]
        full.actions[0].outcome = "pushed"
        full.run = ReleaseRun(id: 7, url: "u", status: "completed", readAt: full.createdAt)
        full.run?.deployConclusion = "success"
        full.live = ReleaseLive(at: full.createdAt, evidence: "e")
        full.approvals[0].shown = ReleaseShown(
            commit: full.commit, changes: ["#1 x"], risks: ["#1 (r)"], checks: ["CI: passed"], recipeVersion: 3, items: ["x"])
        full.approvals[0].ended = ReleaseEnded(at: full.createdAt, by: "sam", why: "w")
        full.tests = [ReleaseTest(id: "t1", title: "t")]
        full.tests[0].effects = [.writes, .reachesPeople]
        full.tests[0].does = "d"
        full.tests[0].approval = "tests-1"
        full.findings = [ReleaseFinding(id: "f1", title: "f", note: "n", at: full.createdAt, session: "s")]
        full.findings?[0].filedAt = full.createdAt
        full.findings?[0].unapproved = true
        full.stopped = ReleaseStop(at: full.createdAt, by: "sam")
        full.messages = [ReleaseMessage(text: "m", at: full.createdAt)]
        full.session = "s"
        full.page = "p"
        try store().transaction { try $0.save(full) }
        full.schema = 2
        #expect(try store().transaction { try $0.record(ReleaseID("acme/api@v1.0")) } == full)
        #expect(try store().transaction { try $0.record(ReleaseID("acme/api@v1.1")) } == nil)
    }

    @Test(arguments: ["", "{", "[]", #"{"schema": 1}"#, "null"])
    func aDamagedFileIsMovedAsideAndStaysReported(_ text: String) throws {
        let id = try ReleaseID("acme/api@v1.0")
        let good = try record("acme/web@v1.0")
        try store().transaction { try $0.save(try record("acme/api@v1.0")); try $0.save(good) }
        let url = store().recordURL(id)
        try Data(text.utf8).write(to: url)

        // The first read, the next one, and one after a restart all say so.
        for _ in 0..<2 {
            let error = #expect(throws: ReleaseError.self) { try store().transaction { try $0.record(id) } }
            #expect(error?.description.contains("v1.0.json.corrupt") == true)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let aside = url.appendingPathExtension("corrupt")
        #expect(try Data(contentsOf: aside) == Data(text.utf8))
        // Nothing starts over by itself, and the other release is fine.
        #expect(throws: ReleaseError.self) { try store().transaction { try $0.save(try record("acme/api@v1.0")) } }
        let (records, unreadable) = store().transaction { $0.records() }
        #expect(records == [good])
        #expect(unreadable.map(\.name) == ["acme/api@v1.0"])

        // Repaired, or deleted, by a person.
        try FileManager.default.removeItem(at: aside)
        try store().transaction { try $0.save(try record("acme/api@v1.0")) }
        #expect(store().transaction { $0.records() }.records.count == 2)
    }

    @Test func aRecordInAnothersPlaceIsNotRead() throws {
        try store().transaction { try $0.save(try record("acme/api@v1.0")) }
        let id = try ReleaseID("acme/api@v2.0")
        try FileManager.default.copyItem(at: store().recordURL(ReleaseID("acme/api@v1.0")), to: store().recordURL(id))
        #expect(throws: ReleaseError.self) { try store().transaction { try $0.record(id) } }
    }

    @Test func aNewerCrowsFileIsLeftAlone() throws {
        let id = try ReleaseID("acme/api@v1.0")
        let url = store().recordURL(id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"schema": 99, "what": "ever"}"#.utf8).write(to: url)
        let error = #expect(throws: ReleaseError.self) { try store().transaction { try $0.save(try record("acme/api@v1.0")) } }
        #expect(error?.description.contains("newer Crow") == true)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aRepoWhoseNameStartsWithADotIsListed() throws {
        let dotted = try record("acme/.github@v1.0")
        try store().transaction { try $0.save(dotted) }
        #expect(store().transaction { $0.records() }.records == [dotted])
        try Data("{".utf8).write(to: store().recordURL(ReleaseID("acme/.github@v1.0")))
        #expect(store().transaction { $0.records() }.unreadable.map(\.name) == ["acme/.github@v1.0"])
    }

    @Test func theNewestReleaseIsFirst() throws {
        try store().transaction {
            try $0.save(try record("acme/api@v1.0", at: 100))
            try $0.save(try record("acme/web@v1.0", at: 300))
            try $0.save(try record("acme/api@v1.1", at: 200))
        }
        #expect(store().transaction { $0.records() }.records.map(\.id) == ["acme/web@v1.0", "acme/api@v1.1", "acme/api@v1.0"])
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers == [])
    }
}
